#Requires -Version 5.1
<#
    Проверка моста на настоящей Windows — в GitHub Actions (windows-latest).

    Зачем: песочница разработки на Linux не умеет PowerShell. Без этого теста
    ошибки класса «PowerShell прочитал двоеточие как имя диска», «нет BOM»,
    «скрытый файл не перезаписывается», «($null | Out-String).TrimEnd() падает»
    доезжают до пользователя. Здесь всё это ловится до мержа.

    Что проверяется:
      1. разбор файлов настоящим парсером PowerShell 5.1 (не tree-sitter);
      2. .bat: без BOM, CRLF, первая строка @echo off, только ASCII;
      3. функции ядра напрямую (dot-source из AST): Reply, Write-Text -Hidden, Send-PendingReports,
         Get-MapEntries, Expand-Placeholders, Quote-Arg, Out-Text, Invoke-Child,
         задания: таймаут -> статус/логи/ожидание/отмена;
      4. сквозной прогон шагов через CLI: ps, python, exec, file (utf8, utf8bom, 1251),
         download и оба вида плагинов;
      5. провал шага останавливает задачу и даёт ненулевой код;
      6. status / plugins / stop запускаются и возвращают 0;
      7. tools\shot.ps1 отвечает на -SelfTest (снимок без экрана и сети);
      8. сложные строки (кавычки, слеши, переносы, кириллица) доходят до шагов без искажений;
      9. профили нескольких проектов на одном ПК: изоляция путей, мьютексов и остановки,
         компактный отчёт задачи, адресность stop/status.

    Логи job-а на GitHub бывают недоступны, поэтому каждая проблема печатается
    ещё и как аннотация `::error title=win_smoke::` — она приходит в check-run и
    читается через API (gh api repos/.../check-runs/<id>/annotations).

    Запуск: powershell -File tools/win_smoke.ps1   (5.1 или 7)
#>

$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'

$RepoRoot = Split-Path -Parent $PSScriptRoot
$script:BridgePath = Join-Path $RepoRoot 'bridge\bridge.ps1'
$script:SmokeOk = Join-Path $RepoRoot 'tests\smoke.json'
$script:SmokeBad = Join-Path $RepoRoot 'tests\smoke-fail.json'
$script:SmokeBadNative = Join-Path $RepoRoot 'tests\smoke-fail-native.json'
$script:SmokeIsolation = Join-Path $RepoRoot 'tests\smoke-isolation.json'
$script:SmokeEscaping = Join-Path $RepoRoot 'tests\smoke-escaping.json'
$script:SmokeJobs = Join-Path $RepoRoot 'tests\smoke-jobs.json'
$script:TmpRoot = Join-Path $RepoRoot 'tests\tmp'

$script:Passed = 0
$script:Failed = 0
$script:FailureList = New-Object System.Collections.ArrayList
$script:DiagList = New-Object System.Collections.ArrayList

function Pass($Text) {
    Write-Host ('  [ok]   ' + $Text) -ForegroundColor Green
    $script:Passed++
}

function Sub($Text, $Max) {
    $flat = ([string]$Text -replace "`r?`n", ' // ')
    if ($flat.Length -gt $Max) { $flat = $flat.Substring(0, $Max) + '...' }
    return $flat
}

# GitHub показывает не больше 10 аннотаций-ошибок на шаг, поэтому провалы
# копятся и уходят одной аннотацией в конце — иначе хвост списка теряется.
function Fail($Text) {
    $flat = ([string]$Text -replace "`r?`n", ' | ')
    Write-Host ('  [FAIL] ' + $flat) -ForegroundColor Red
    $null = $script:FailureList.Add($flat)
    $script:Failed++
}

function Diag($Label, $Text) {
    $null = $script:DiagList.Add($Label + ': ' + (Sub $Text 1200))
}

function Section($Text) {
    Write-Host ''
    Write-Host ('=== ' + $Text) -ForegroundColor Cyan
    Write-Host ('::notice title=win_smoke::' + $Text)
}

function Check-Syntax {
    Section 'разбор настоящим парсером PowerShell'
    $files = @(Get-ChildItem (Join-Path $RepoRoot 'bridge') -Filter '*.ps1' | ForEach-Object { $_.FullName })
    $plugins = Join-Path $RepoRoot 'plugins'
    if (Test-Path $plugins) {
        $files += @(Get-ChildItem $plugins -Recurse -Filter '*.ps1' -ErrorAction SilentlyContinue |
                    ForEach-Object { $_.FullName })
    }
    if ($PSCommandPath) { $files += @($PSCommandPath) }
    foreach ($file in $files) {
        if (-not $file -or -not (Test-Path $file)) { Fail ('нет файла: ' + $file); continue }
        $errors = $null
        $null = [System.Management.Automation.Language.Parser]::ParseFile($file, [ref]$null, [ref]$errors)
        if ($errors -and $errors.Count -gt 0) {
            foreach ($e in $errors) {
                Fail ('{0}:{1}: {2}' -f (Split-Path $file -Leaf), $e.Extent.StartLineNumber, $e.Message)
            }
        } else {
            Pass ('разбирается: ' + (Split-Path $file -Leaf))
        }
    }
}

function Check-Bats {
    Section 'bat-файлы'
    $bats = @(Get-ChildItem $RepoRoot -Filter '*.bat' -ErrorAction SilentlyContinue)
    if ($bats.Count -eq 0) { Fail 'не найдено ни одного .bat'; return }
    foreach ($bat in $bats) {
        $bytes = [IO.File]::ReadAllBytes($bat.FullName)
        $problems = @()
        if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
            $problems += 'BOM (cmd его не понимает)'
        }
        $text = [Text.Encoding]::UTF8.GetString($bytes)
        if ($text -notmatch "`r`n") { $problems += 'нет CRLF' }
        if (-not $text.StartsWith('@echo off')) { $problems += 'первая строка не @echo off' }
        if ($text -match '[^\x00-\x7F]') { $problems += 'есть не-ASCII' }
        if ($problems.Count -gt 0) { Fail ('{0}: {1}' -f $bat.Name, ($problems -join ', ')) }
        else { Pass $bat.Name }
    }
}

function Get-BridgeFunctionAst {
    <# Разбираем bridge.ps1 и отдаём определения функций. Само подключение
       делается в области видимости скрипта: если подключить внутри функции,
       функции исчезнут вместе с её областью, и Check-* их не увидят. #>
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:BridgePath, [ref]$null, [ref]$null)
    return @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true))
}

function Check-Computers {
    Section 'идентичность нескольких ПК (без сети)'
    $originalName = $script:HostId
    try {
        $script:ProfileName = 'default'
        Initialize-ComputerIdentity
        $firstId = $script:HostId
        if ($firstId.Length -le 64 -and $firstId -ne $originalName) { Pass 'новая установка: уникальный id' }
        else { Fail 'новая установка: id не создан' }
        $script:HostId = $originalName
        Initialize-ComputerIdentity
        if ($script:HostId -eq $firstId) { Pass 'id сохраняется при перезапуске' } else { Fail 'id изменился' }
        Remove-Item (Join-Path $script:HomeDir 'host.id') -Force
        $script:HostId = $originalName
        Initialize-ComputerIdentity
        if ($script:HostId -ne $firstId) { Pass 'одинаковые имена Windows не конфликтуют' } else { Fail 'коллизия id' }
        Remove-Item (Join-Path $script:HomeDir 'host.id') -Force
        Save-Token ('a' * 64)
        $script:HostId = $originalName
        Initialize-ComputerIdentity
        if ($script:HostId -eq $originalName) { Pass 'старый токен сохраняет прежний host id' } else { Fail 'сломана совместимость' }
        $inventory = Get-ComputerMeta
        if ($inventory.actions -contains 'ps' -and $inventory.root -eq $script:RepoDir) { Pass 'инвентаризация возможностей' }
        else { Fail 'неполная инвентаризация' }
        if ($inventory.schema_need -ge 1 -and $null -ne $inventory.schema_db) { Pass ('инвентаризация: схема БД ' + $inventory.schema_db + ' из ' + $inventory.schema_need) }
        else { Fail 'в meta ПК нет schema_need/schema_db' }
        $script:Token = ''
        if (Test-Path $script:TokenFile) { Remove-Item $script:TokenFile -Force }
        if (Test-Path (Join-Path $script:HomeDir 'host.id')) { Remove-Item (Join-Path $script:HomeDir 'host.id') -Force }
        $script:ProfileName = 'work'
        Initialize-ComputerIdentity
        if ($script:HostId -match '-work-[0-9a-f]{32}$' -and $script:HostId.Length -le 64) {
            Pass 'профиль work: уникальный hostname с суффиксом'
        } else { Fail ('hostname профиля: ' + $script:HostId) }
    } catch { Fail ('computers: ' + $_.Exception.Message) }
    finally {
        $script:ProfileName = 'default'
        $script:HostId = $originalName
        $script:Token = ''
        if (Test-Path $script:TokenFile) { Remove-Item $script:TokenFile -Force }
        if (Test-Path (Join-Path $script:HomeDir 'host.id')) { Remove-Item (Join-Path $script:HomeDir 'host.id') -Force }
    }
}

function Check-CoreFunctions {
    try {
        $r = Reply 'ok' 'готово' @{ extra = 1 }
        if ($r.status -eq 'ok' -and $r.extra -eq 1 -and $r.output -eq 'готово') { Pass 'Reply' }
        else { Fail 'Reply: неверная форма ответа' }
    } catch { Fail ('Reply: ' + $_.Exception.Message) }

    try {
        $malformed = 'A' + [char]0xD800 + [char]0xDC00 + [char]0xD800 + [char]0xFFFD + [char]1 + "`t`r`nZ"
        $safe = ConvertTo-RelaySafeText $malformed
        if ($safe -ceq ('A' + [char]0xD800 + [char]0xDC00 + '???' + "`t`r`nZ")) {
            $json = ConvertTo-RelaySafeJson (ConvertTo-Json -InputObject @{ result = @{ output = $malformed; literal = '\u0001' } } -Depth 10 -Compress)
            $parsed = $json | ConvertFrom-Json
            $roundtrip = $parsed.result.output
            if ($roundtrip -cne $safe -or $parsed.result.literal -cne '\u0001') { throw 'строка не прошла JSON round-trip' }
            Pass 'RPC sanitizer: суррогаты, replacement, control chars и JSON'
        } else { Fail ('RPC sanitizer: неверный результат ' + $safe) }
    } catch { Fail ('RPC sanitizer: ' + $_.Exception.Message) }

    try {
        $titlePath = Join-Path $script:HomeDir 'title-smoke.txt'
        $task = @{ steps = @(@{ action = 'file'; path = $titlePath; content = 'step title smoke'; title = 'smoke title' }) }
        $result = Invoke-Task -Local -Task $task
        if ($result.status -eq 'ok' -and $result.steps[0].title -eq 'smoke title' -and (Test-Path $titlePath)) {
            Pass 'step title: сохраняется в локальном result'
        } else { throw ('result status/title/output: ' + $result.status + '/' + $result.steps[0].title + '/' + $result.steps[0].output) }
        Remove-Item $titlePath -Force -ErrorAction SilentlyContinue
    } catch { Fail ('step title result: ' + $_.Exception.Message) }

    try {
        $utf16Path = Join-Path $script:HomeDir 'utf16-output.log'
        $utf16 = [Text.Encoding]::Unicode.GetPreamble() + [Text.Encoding]::Unicode.GetBytes("wsl: привет`r`n")
        [IO.File]::WriteAllBytes($utf16Path, $utf16)
        $decoded = Read-RelayJobLogText -LogPath $utf16Path -CodePage 65001 -MaxChars 100
        if ($decoded.text -ceq "wsl: привет`r`n") { Pass 'job logs: автоопределение UTF-16LE BOM' }
        else { Fail ('job logs UTF-16: ' + $decoded.text) }
        Remove-Item $utf16Path -Force
    } catch { Fail ('job logs UTF-16: ' + $_.Exception.Message) }

    try {
        $f = Join-Path $script:HomeDir 'hidden.txt'
        Write-Text -Path $f -Text 'первый' -Hidden
        $attrs = [IO.File]::GetAttributes($f)
        $isHidden = (($attrs -band [IO.FileAttributes]::Hidden) -eq [IO.FileAttributes]::Hidden)
        if ($isHidden -and ((Read-Text $f) -eq 'первый')) { Pass 'скрытый файл: пишется и читается' }
        else { Fail ('скрытый файл: hidden={0}, содержимое="{1}"' -f $isHidden, (Read-Text $f)) }
        Write-Text -Path $f -Text 'второй' -Hidden
        if ((Read-Text $f) -eq 'второй') { Pass 'скрытый файл: перезапись' } else { Fail 'скрытый файл: перезапись не сработала' }
    } catch { Fail ('скрытый файл: ' + $_.Exception.Message) }

    try {
        # @($null) — это массив из одного $null, а не пустой: именно на этом живой
        # мост падал каждый круг («не удается найти свойство tries»), и ошибка
        # выглядела как «канал недоступен».
        $script:PendingReports = $null
        Send-PendingReports
        Pass 'повтор отчётов: пустой список не падает'
    } catch { Fail ('повтор отчётов: ' + $_.Exception.Message) }

    try {
        $script:PendingReports = @(@{ task = 'smoke-task'; status = 'error'; result = @{ steps = @(@{ output = 'сохранено' }) }; error = 'x'; tries = 3 })
        Save-PendingReports
        $script:PendingReports = @()
        Load-PendingReports
        if (@($script:PendingReports).Count -eq 1 -and $script:PendingReports[0].task -eq 'smoke-task' -and
            $script:PendingReports[0].result.steps[0].output -eq 'сохранено') {
            Pass 'pending report: сохраняется и переживает перезапуск'
        } else { throw ('неверное содержимое сохранённого отчёта: ' + (ConvertTo-Json -InputObject $script:PendingReports -Depth 20 -Compress)) }
        $script:PendingReports = @()
        Save-PendingReports
    } catch { Fail ('pending report persistence: ' + $_.Exception.Message) }

    try {
        $fromHash = @(Get-MapEntries @{ a = 1; b = 2 }) | Sort-Object { $_.name }
        $fromObject = @(Get-MapEntries ([pscustomobject]@{ a = 1; b = 2 })) | Sort-Object { $_.name }
        if ($fromHash.Count -eq 2 -and $fromObject.Count -eq 2 -and
            $fromHash[0].name -eq 'a' -and $fromObject[1].value -eq 2) { Pass 'Get-MapEntries: hashtable и PSCustomObject' }
        else { Fail ('Get-MapEntries: hashtable={0}, object={1} (нужно по 2)' -f $fromHash.Count, $fromObject.Count) }
    } catch { Fail ('Get-MapEntries: ' + $_.Exception.Message) }

    try {
        if ((Quote-Arg 'a b') -eq '"a b"') { Pass 'Quote-Arg: пробел в кавычках' } else { Fail ('Quote-Arg: ' + (Quote-Arg 'a b')) }
        if ((Quote-Arg 'plain') -eq 'plain') { Pass 'Quote-Arg: простое слово без кавычек' } else { Fail ('Quote-Arg: ' + (Quote-Arg 'plain')) }
    } catch { Fail ('Quote-Arg: ' + $_.Exception.Message) }

    try {
        if ((Out-Text $null) -eq '') { Pass 'Out-Text: null -> пустая строка' } else { Fail 'Out-Text: null не дал пустую строку' }
        if ((Out-Text 'x') -eq 'x') { Pass 'Out-Text: строка как есть' } else { Fail 'Out-Text: строка исказилась' }
    } catch { Fail ('Out-Text: ' + $_.Exception.Message) }

    try {
        $spec = [pscustomobject]@{ action = 'exec'; file = '{dir}/x.exe'; args = @('{text}') }
        $step = [pscustomobject]@{ action = 'demo'; text = 'hi' }
        $inner = Expand-Placeholders $spec $step 'C:\plug'
        if ($inner['file'] -eq 'C:\plug/x.exe' -and @($inner['args'])[0] -eq 'hi') { Pass 'Expand-Placeholders: {dir} и поле шага' }
        else { Fail ('Expand-Placeholders: file={0} args={1}' -f $inner['file'], (@($inner['args']) -join ',')) }
    } catch { Fail ('Expand-Placeholders: ' + $_.Exception.Message) }

    try {
        $run = Invoke-Child -File 'cmd.exe' -Arguments '/c echo hello' -TimeoutSec 30
        if ($run.code -eq 0 -and $run.out -match 'hello') { Pass 'Invoke-Child: код возврата и вывод' }
        else { Fail ('Invoke-Child: code={0} out="{1}"' -f $run.code, $run.out) }
    } catch { Fail ('Invoke-Child: ' + $_.Exception.Message) }
    try {
        $before = $env:PYTHONIOENCODING
        try {
            $env:PYTHONIOENCODING = 'cp1251'
            $r = Invoke-PythonStep @{ code = 'import sys; print("Привет 🌍"); print("Ошибка", file=sys.stderr); sys.exit(7)' }
            if ($env:PYTHONIOENCODING -ne 'cp1251') { throw 'parent environment changed' }
        } finally { $env:PYTHONIOENCODING = $before }
        if ($r.status -ne 'error' -or $r.output -cne "Привет 🌍`n[stderr]`nОшибка`n[код возврата: 7]") { throw $r.output }
        $step = @{ file = 'python'; args = @('-c', 'import sys; sys.stdout.buffer.write(bytes.fromhex("cff0e8e2e5f2")); sys.stderr.buffer.write(bytes.fromhex("d09ed188d0b8d0b1d0bad0b0"))'); outputEncoding = 1251; stderrEncoding = 'utf-8' }
        $r = Invoke-ExecStep $step
        if ($r.status -ne 'ok' -or $r.output -cne "Привет`n[stderr]`nОшибка") { throw $r.output }
        $step.Remove('outputEncoding')
        $step.Remove('stderrEncoding')
        $step.stdoutEncoding = 'windows-1251'
        $r = Invoke-ExecStep $step
        if ($r.status -ne 'ok' -or $r.output -cne "Привет`n[stderr]`nОшибка") { throw $r.output }
        $r = Invoke-ExecStep @{ file = 'missing-program.exe'; outputEncoding = 'bad-encoding' }
        if ($r.status -ne 'error' -or $r.output -notmatch 'Invalid outputEncoding') { throw $r.output }
        $r = Invoke-ExecStep @{ file = 'python'; args = @('-c', 'import sys; sys.stdout.buffer.write(bytes.fromhex("8fe0a8a2a5e2"))'); outputEncoding = 'cp866' }
        if ($r.status -ne 'ok' -or $r.output -cne 'Привет') { throw $r.output }
        $r = Invoke-ExecStep @{ file = 'python'; args = @('-c', 'import sys; sys.stdout.buffer.write(bytes.fromhex("d09fd180d0b8d0b2d0b5d182"))') }
        if ($r.status -ne 'ok' -or $r.output -cne 'Привет') { throw $r.output }
        # По таймауту шаг больше не «error»: процесс продолжает работать как
        # фоновое задание. Проверяем именно это и отменяем, чтобы не мешать дальше.
        $r = Invoke-PythonStep @{ code = 'import time; print("Привет"); time.sleep(10)'; timeout = 2 }
        if ($r.status -ne 'timeout' -or $r.output -notmatch 'Привет' -or $r.output -notmatch 'таймаут') { throw $r.output }
        $jobId = [string]$r.job
        if (-not $jobId) { throw ('таймаут без id задания: ' + $r.output) }
        $cancel = Invoke-JobStep @{ op = 'cancel'; id = $jobId }
        if ($cancel.status -ne 'ok') { throw ('отмена после таймаута: ' + (Sub $cancel.output 200)) }
        $after = Get-RelayJobInfo $jobId
        if ($after.state -ne 'cancelled') { throw ('состояние после отмены: ' + [string]$after.state) }
        Pass 'python/exec: UTF-8, CP1251, stderr, exit status, validation'
    } catch { Fail ('child encoding: ' + $_.Exception.Message) }


    try {
        $started = Get-Date
        $run = Invoke-Child -File 'cmd.exe' -Arguments '/c ping -n 6 127.0.0.1 >nul' -TimeoutSec 1
        $seconds = [int]((Get-Date) - $started).TotalSeconds
        if ($run.timedout -and $seconds -lt 10) { Pass ('Invoke-Child: таймаут сработал за ' + $seconds + ' с') }
        else { Fail ('Invoke-Child: таймаут не сработал (timedout={0}, {1} с)' -f $run.timedout, $seconds) }
    } catch { Fail ('Invoke-Child таймаут: ' + $_.Exception.Message) }
}

function Invoke-BridgeCli {
    <# Мост запускаем отдельным процессом: exit внутри него не должен убивать тест. #>
    param([string[]]$Arguments)
    $out = & powershell -NoProfile -ExecutionPolicy Bypass -File $script:BridgePath @Arguments 2>&1
    $code = $LASTEXITCODE
    return @{ code = $code; text = ($out | Out-String); lines = $out }
}

function Check-Profiles {
    Section 'профили: изоляция на одном ПК и компактный отчёт'
    $saved = @{
        user = $env:USERPROFILE
        home = $script:HomeDir
        name = $script:ProfileName
        root = $script:RepoDir
        profiles = $script:ProfilesRoot
        mutex = $script:MutexName
        config = $script:ConfigFile
        token = $script:TokenFile
        session = $script:SessionFile
        logdir = $script:LogDir
        logfile = $script:LogFile
        migrated = $script:MigratedFile
    }
    $tmp = Join-Path $script:TmpRoot ('profiles-' + [guid]::NewGuid().ToString('N'))
    try {
        New-Item -ItemType Directory -Path $tmp -Force | Out-Null
        $env:USERPROFILE = $tmp
        # legacy-каталог остаётся профилем default: токен и одобренный ПК не теряются
        New-Item -ItemType Directory -Path (Join-Path $tmp 'relay') -Force | Out-Null
        Set-Content -Path (Join-Path $tmp 'relay\config.json') -Value '{}' -Encoding ASCII
        $null = Initialize-RelayProfile 'personal'
        if ($script:HomeDir -eq (Join-Path $tmp 'relay') -and $script:MutexName -eq 'relay-agent') {
            Pass 'personal -> legacy default: тот же каталог и мьютекс'
        } else { Fail ('legacy default: ' + $script:HomeDir + ' / ' + $script:MutexName) }

        $null = Initialize-RelayProfile 'work'
        $workHome = $script:HomeDir
        $workToken = $script:TokenFile
        $workMutex = $script:MutexName
        if ($workHome -eq (Join-Path $tmp 'relay\profiles\work') -and $workMutex -eq 'relay-agent-work' -and
            $workToken -eq (Join-Path $workHome 'channel.token')) {
            Pass 'профиль work: отдельный каталог, токен и мьютекс'
        } else { Fail ('профиль work: ' + $workHome + ' / ' + $workMutex + ' / ' + $workToken) }
        Save-Token ('w' * 64)
        $null = Initialize-RelayProfile 'lab'
        $labToken = $script:TokenFile
        $script:Token = ''
        if ($labToken -ne $workToken -and -not (Test-Path $labToken)) {
            Pass 'токены профилей изолированы'
        } else { Fail 'токен одного профиля виден другому' }
        if ($script:MutexName -eq 'relay-agent-lab' -and $script:SessionFile -eq (Join-Path $script:HomeDir 'session.json')) {
            Pass 'сессия и мьютекс lab отдельны'
        } else { Fail 'сессия и мьютекс lab не изолированы' }

        # адресная остановка: не трогает чужие окна
        function Get-CimInstance {
            param([string]$Filter)
            $b = 'powershell -NoProfile -File C:\relay\bridge.ps1 run -Profile '
            return @(
                [pscustomobject]@{ ProcessId = 1001; CommandLine = $b + 'default' },
                [pscustomobject]@{ ProcessId = 1002; CommandLine = $b + 'work' },
                [pscustomobject]@{ ProcessId = 1003; CommandLine = $b + 'lab' }
            )
        }
        $onlyDefault = @(Get-RelayStopTargets -ProfileName 'default')
        $onlyWork = @(Get-RelayStopTargets -ProfileName 'work')
        $everything = @(Get-RelayStopTargets -All)
        if ($onlyDefault.Count -eq 1 -and $onlyDefault[0].ProcessId -eq 1001 -and
            $onlyWork.Count -eq 1 -and $onlyWork[0].ProcessId -eq 1002 -and $everything.Count -eq 3) {
            Pass 'stop: адресность по профилю и режим -All'
        } else { Fail ('stop targets: default=' + $onlyDefault.Count + ' work=' + $onlyWork.Count + ' all=' + $everything.Count) }
        Remove-Item Function:Get-CimInstance -Force

        # генератор тонкого батника: ASCII, CRLF, без BOM
        $script:RepoDir = $tmp
        if ((Add-RelayProfileLauncher -Name 'work') -eq 0) {
            $batPath = Join-Path $tmp 'start-work.bat'
            $bytes = [IO.File]::ReadAllBytes($batPath)
            $text = [Text.Encoding]::ASCII.GetString($bytes)
            if ($text.StartsWith('@echo off') -and $text -match 'call "%~dp0start\.bat" work' -and
                $text -match "`r`n" -and -not ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF)) {
                Pass 'add-profile.bat: создаёт ASCII CRLF батник без BOM'
            } else { Fail ('созданный батник битый: ' + ($text -replace "`r`n", ' // ')) }
        } else { Fail 'Add-RelayProfileLauncher вернул ошибку' }

        # компактный отчёт: без дублирования вывода всех шагов
        $full = [ordered]@{
            host = 'PC'; agent = 'smoke'; started = 'a'; finished = 'b'; status = 'ok'
            steps = @(
                [ordered]@{ action = 'ps'; status = 'ok'; output = ('x' * 9000); ms = 10 }
                [ordered]@{ action = 'exec'; status = 'ok'; output = 'последний вывод'; ms = 20; job = 'job-1' }
            )
        }
        $compact = ConvertTo-CompactTaskResult $full
        if ($null -eq $compact.steps[0].PSObject.Properties['output'] -and
            $compact.output -eq 'последний вывод' -and $compact.steps[1].job -eq 'job-1' -and
            $compact.status -eq 'ok') {
            Pass 'компактный result: сводка шагов + один вывод'
        } else { Fail ('компактный result: ' + (ConvertTo-Json -InputObject $compact -Depth 10 -Compress)) }
        $single = ConvertTo-CompactTaskResult @{ status = 'ok'; steps = @(@{ action = 'ps'; status = 'ok'; output = ('y' * 9000) }) }
        if ($single.output.Length -le 6000 -and $single.output.EndsWith('[обрезано]')) {
            Pass 'компактный result: длинный вывод обрезается'
        } else { Fail 'компактный result не обрезает длинный вывод' }
    } catch { Fail ('профили: ' + $_.Exception.Message) }
    finally {
        Remove-Item Function:Get-CimInstance -Force -ErrorAction SilentlyContinue
        $env:USERPROFILE = $saved.user
        $script:HomeDir = $saved.home
        $script:ProfileName = $saved.name
        $script:RepoDir = $saved.root
        $script:ProfilesRoot = $saved.profiles
        $script:MutexName = $saved.mutex
        $script:ConfigFile = $saved.config
        $script:TokenFile = $saved.token
        $script:SessionFile = $saved.session
        $script:LogDir = $saved.logdir
        $script:LogFile = $saved.logfile
        $script:MigratedFile = $saved.migrated
    }
}

function Check-StepOutputLimits {
    Section 'вывод шагов: relay_steps до 20000, result.output прежние 6000 (без сети)'
    try {
        $marker = '[обрезано]'
        $short = Limit-RelayOutput ('a' * 5000) 20000
        $midLog = Limit-RelayOutput ('b' * 9000) 20000
        $midResult = Limit-RelayOutput ('b' * 9000) 6000
        $longLog = Limit-RelayOutput ('c' * 25000) 20000
        $longResult = Limit-RelayOutput ('c' * 25000) 6000
        $exact = Limit-RelayOutput ('d' * 20000) 20000
        $over = Limit-RelayOutput ('d' * 20001) 20000
        if ($short.Length -eq 5000 -and $short.IndexOf($marker) -lt 0 -and
            $midLog.Length -eq 9000 -and $midLog.IndexOf($marker) -lt 0 -and
            $midResult.Length -eq 6000 -and $midResult.EndsWith($marker) -and $midResult.StartsWith('b' * 100) -and
            $longLog.Length -eq 20000 -and $longLog.EndsWith($marker) -and
            $longResult.Length -eq 6000 -and $longResult.EndsWith($marker) -and
            $exact.Length -eq 20000 -and $exact.IndexOf($marker) -lt 0 -and
            $over.Length -eq 20000 -and $over.EndsWith($marker)) {
            Pass 'Limit-RelayOutput: <6000 без пометки, 6000-20000 в журнал целиком, >20000 с пометкой внутри предела'
        } else {
            Fail ('Limit-RelayOutput: short={0} midLog={1} midResult={2} longLog={3} longResult={4} exact={5} over={6}' -f $short.Length, $midLog.Length, $midResult.Length, $longLog.Length, $longResult.Length, $exact.Length, $over.Length)
        }
    } catch { Fail ('Limit-RelayOutput: ' + $_.Exception.Message) }

    # Содержимое и граница >20000, а не только верхний предел: повторяющийся
    # узор даёт проверяемый префикс на каждой позиции.
    try {
        $marker = '[обрезано]'
        $pattern = '0123456789' * 3000
        $patternLog = Limit-RelayOutput $pattern 20000
        $patternResult = Limit-RelayOutput $pattern 6000
        $patternMid = '0123456789' * 900
        $overText = ('0123456789' * 2000) + 'x'
        $overLog = Limit-RelayOutput $overText 20000
        if ($patternLog.Length -eq 20000 -and $patternLog.Substring(0, 19986) -ceq $pattern.Substring(0, 19986) -and $patternLog.EndsWith($marker) -and
            $patternResult.Length -eq 6000 -and $patternResult.Substring(0, 5986) -ceq $pattern.Substring(0, 5986) -and $patternResult.EndsWith($marker) -and
            (Limit-RelayOutput $patternMid 20000) -ceq $patternMid -and
            $overLog.Length -eq 20000 -and $overLog.Substring(0, 19986) -ceq $overText.Substring(0, 19986) -and $overLog.EndsWith($marker)) {
            Pass 'Limit-RelayOutput >20000: содержимое префикса и граница 20000/20001'
        } else {
            Fail ('Limit-RelayOutput содержимое: patternLog={0} patternResult={1} overLog={2}' -f $patternLog.Length, $patternResult.Length, $overLog.Length)
        }
    } catch { Fail ('Limit-RelayOutput содержимое: ' + $_.Exception.Message) }

    # Суррогатная пара ровно на границе обрезки: разрезать нельзя ни в одну сторону.
    try {
        $marker = '[обрезано]'
        $emoji = [string][char]0xD83D + [string][char]0xDE00
        $splitText = ('a' * 5985) + $emoji + ('b' * 100)
        $splitLog = Limit-RelayOutput $splitText 6000
        $pairText = ('a' * 5984) + $emoji + ('b' * 100)
        $pairLog = Limit-RelayOutput $pairText 6000
        if ($splitLog.Length -eq 5999 -and $splitLog.EndsWith($marker) -and $splitLog.Substring(0, 5985) -ceq ('a' * 5985) -and (ConvertTo-RelaySafeText $splitLog) -ceq $splitLog -and
            $pairLog.Length -eq 6000 -and $pairLog.IndexOf($emoji) -ge 0 -and $pairLog.Substring(0, 5986) -ceq $pairText.Substring(0, 5986) -and (ConvertTo-RelaySafeText $pairLog) -ceq $pairLog) {
            Pass 'Limit-RelayOutput: суррогатная пара на границе не разрезается'
        } else {
            Fail ('суррогатная граница: split={0} pair={1}' -f $splitLog.Length, $pairLog.Length)
        }
    } catch { Fail ('суррогатная граница: ' + $_.Exception.Message) }

    # Тот же запрет на хвостовой обрезке лога: хвост не начинается с младшего суррогата.
    try {
        $emoji = [string][char]0xD83D + [string][char]0xDE00
        $tailPath = Join-Path $script:HomeDir 'surrogate-tail.log'
        [IO.File]::WriteAllText($tailPath, ('a' * 99) + $emoji + ('b' * 100), (New-Object Text.UTF8Encoding($false)))
        $tailRead = Read-RelayJobLogText -LogPath $tailPath -CodePage 65001 -MaxChars 101
        Remove-Item $tailPath -Force
        if ($tailRead.text -ceq ('b' * 100) -and $tailRead.truncated) {
            Pass 'Read-RelayJobLogText: хвост не начинается с разрезанной суррогатной пары'
        } else {
            Fail ('хвост лога: длина={0} truncated={1} начало="{2}"' -f $tailRead.text.Length, $tailRead.truncated, (Sub $tailRead.text 30))
        }
    } catch { Fail ('хвост лога: ' + $_.Exception.Message) }

    # Сквозной путь без сети: настоящий python-шаг через Invoke-Task (для
    # ps/python/exec дальше один общий Join-StepRun; прямой ps в процессе
    # smoke невозможен — функции ядра грузятся из AST без $PSScriptRoot, а
    # ps идёт в smoke через CLI-процесс). Send-StepLog перехвачен локальной
    # подменой этой проверки (не течёт в остальные).
    # Один и тот же вывод проверяем в трёх местах: журнал relay_steps,
    # локальный steps[].output и компактный result.output вызывающей стороне.
    function Send-StepLog {
        param([string]$TaskId, [string]$Action, [string]$Status, [string]$Output, [int]$Ms, [string]$Title = '')
        $script:CapturedStepLog = $Output
        return $true
    }
    function Stop-TaskChildren { return @{ killed = 0; kept = 0 } }
    $cases = @(
        @{ name = 'короткий (<6000)'; code = "import sys; sys.stdout.write('short-output')"; kind = 'short' },
        @{ name = 'средний (6000-20000)'; code = "import sys; sys.stdout.write('x' * 9000)"; kind = 'mid' },
        @{ name = 'длинный (>20000)'; code = "import sys; sys.stdout.write('0123456789' * 2500)"; kind = 'long' }
    )
    foreach ($case in $cases) {
        try {
            $script:CapturedStepLog = $null
            $task = @{ id = [guid]::NewGuid().ToString(); steps = @(@{ action = 'python'; code = $case.code }) }
            $result = Invoke-Task -Task $task
            $local = [string]$result.steps[0].output
            $logged = [string]$script:CapturedStepLog
            $compact = ConvertTo-CompactTaskResult $result
            $compactOut = [string]$compact.output
            $caseOk = $false
            if ($case.kind -eq 'short') {
                $caseOk = ($result.status -eq 'ok' -and $logged.Trim() -eq 'short-output' -and $local.Trim() -eq 'short-output' -and $compactOut.Trim() -eq 'short-output' -and $logged.IndexOf('обрезано') -lt 0)
            } elseif ($case.kind -eq 'mid') {
                $caseOk = ($result.status -eq 'ok' -and $logged.Trim() -ceq ('x' * 9000) -and $logged.IndexOf('обрезано') -lt 0 -and $local.Length -le 6000 -and $local.EndsWith('[обрезано]') -and $compactOut.Length -le 6000 -and $compactOut.EndsWith('[обрезано]'))
            } else {
                $caseOk = ($result.status -eq 'ok' -and $logged.Length -eq 20000 -and $logged.EndsWith('[обрезано]') -and $logged.Substring(0, 19986) -ceq (('0123456789' * 2500).Substring(5000, 19986)) -and $logged.IndexOf('полный вывод в') -lt 0 -and $local.Length -le 6000 -and $local.EndsWith('[обрезано]') -and $compactOut.Length -le 6000 -and $compactOut.EndsWith('[обрезано]'))
            }
            if ($caseOk) {
                Pass ('вывод шага ' + $case.name + ': relay_steps=' + $logged.Length + ', локальный=' + $local.Length + ', result.output=' + $compactOut.Length)
            } else {
                Fail ('вывод шага ' + $case.name + ': status={0} relay_steps={1} локальный={2} result.output={3} журнал="{4}"' -f $result.status, $logged.Length, $local.Length, $compactOut.Length, (Sub $logged 200))
            }
        } catch { Fail ('вывод шага ' + $case.name + ': ' + $_.Exception.Message) }
    }

    # Суммарно >20000 при непереполненных по отдельности потоках: Limit-StepText
    # обрежет объединённый текст, поэтому каталог задания обязан остаться —
    # иначе пометка обещала бы полный лог в удалённом каталоге.
    try {
        $idsBefore = @(Get-RelayJobIds)
        $combined = Invoke-PythonStep @{ code = "import sys; sys.stdout.write('a' * 12000); sys.stderr.write('b' * 12000)" }
        $combinedIds = @()
        foreach ($jobId in @(Get-RelayJobIds)) { if ($idsBefore -notcontains $jobId) { $combinedIds += $jobId } }
        $combinedDir = ''
        $combinedBytes = 0
        if ($combinedIds.Count -eq 1) {
            $combinedDir = [string](Get-RelayJobDir $combinedIds[0])
            $stdoutPath = Join-Path $combinedDir 'stdout.log'
            if ([IO.File]::Exists($stdoutPath)) { $combinedBytes = (Get-Item $stdoutPath).Length }
        }
        $combinedOut = [string]$combined.output
        if ($combined.status -eq 'ok' -and $combinedOut.Length -eq 20000 -and $combinedOut.EndsWith('[обрезано]') -and $combinedOut.IndexOf('[stderr]') -ge 0 -and $combinedOut.IndexOf('полный вывод в') -lt 0 -and $combinedIds.Count -eq 1 -and (Test-Path $combinedDir) -and $combinedBytes -eq 12000) {
            Pass 'суммарный вывод >20000: каталог задания сохранён, пометка путь не обещает'
        } else {
            Fail ('суммарный вывод: status={0} len={1} jobs={2} bytes={3} out="{4}"' -f $combined.status, $combinedOut.Length, $combinedIds.Count, $combinedBytes, (Sub $combinedOut 200))
        }
        foreach ($jobId in $combinedIds) { Remove-RelayJobDir $jobId }
    } catch { Fail ('суммарный вывод: ' + $_.Exception.Message) }
}

function Check-StepLogProtection {
    Section 'защитная обрезка Send-StepLog при записи в relay_steps (без сети)'
    function Get-Token { return 'token-test' }
    function Invoke-Rpc {
        param($Fn, $Body)
        $script:CapturedRpcFn = $Fn
        $script:CapturedRpcBody = $Body
        return $true
    }
    try {
        $pattern = '0123456789' * 2500
        $script:CapturedRpcBody = $null
        $sent = Send-StepLog -TaskId 'task-1' -Action 'ps' -Status 'ok' -Output $pattern -Ms 1
        $bodyOut = [string]$script:CapturedRpcBody.p_output
        if ($sent -eq $true -and $script:CapturedRpcFn -eq 'relay_step' -and $bodyOut.Length -eq 20000 -and $bodyOut.Substring(0, 19986) -ceq $pattern.Substring(0, 19986) -and $bodyOut.EndsWith('[обрезано]')) {
            Pass 'Send-StepLog: 25000 -> 20000 с содержимым префикса и пометкой'
        } else { Fail ('Send-StepLog длинный: sent={0} len={1}' -f $sent, $bodyOut.Length) }
    } catch { Fail ('Send-StepLog длинный: ' + $_.Exception.Message) }
    try {
        $emoji = [string][char]0xD83D + [string][char]0xDE00
        $splitText = ('a' * 19985) + $emoji + ('b' * 100)
        $script:CapturedRpcBody = $null
        $null = Send-StepLog -TaskId 'task-1' -Action 'ps' -Status 'ok' -Output $splitText -Ms 1
        $bodyOut = [string]$script:CapturedRpcBody.p_output
        if ($bodyOut.Length -eq 19999 -and $bodyOut.EndsWith('[обрезано]') -and (ConvertTo-RelaySafeText $bodyOut) -ceq $bodyOut) {
            Pass 'Send-StepLog: суррогатная пара на границе 20000 не разрезается'
        } else { Fail ('Send-StepLog суррогат: len={0}' -f $bodyOut.Length) }
        $script:CapturedRpcBody = $null
        $null = Send-StepLog -TaskId 'task-1' -Action 'ps' -Status 'ok' -Output ('z' * 9000) -Ms 1
        $bodyOut = [string]$script:CapturedRpcBody.p_output
        if ($bodyOut -ceq ('z' * 9000)) { Pass 'Send-StepLog: 9000 без обрезки' }
        else { Fail ('Send-StepLog 9000: len={0}' -f $bodyOut.Length) }
    } catch { Fail ('Send-StepLog суррогат/9000: ' + $_.Exception.Message) }
}

function Check-JobOutputLimits {
    Section 'job logs/status: лимиты журнала и сводки (без сети)'
    $jobId = ''
    try {
        $code = "import sys,time; sys.stdout.write('stdout-start-' + 'a' * 14000 + 'stdout-end'); sys.stderr.write('stderr-start-' + 'b' * 14000 + 'stderr-end'); sys.stdout.flush(); sys.stderr.flush(); time.sleep(20)"
        $r = Invoke-PythonStep @{ code = $code; timeout = 2 }
        $jobId = [string]$r.job
        if ($r.status -ne 'timeout' -or -not $jobId) { throw ('задание не ушло в фон: status={0} job={1} out="{2}"' -f $r.status, $jobId, (Sub $r.output 200)) }
        $logsBoth = Invoke-JobStep @{ op = 'logs'; id = $jobId }
        $bothText = [string]$logsBoth.output
        if ($logsBoth.status -eq 'ok' -and $bothText.Length -le 20000 -and $bothText.Contains('stdout-end') -and $bothText.Contains('stderr-end') -and $bothText.IndexOf('stdout-start-') -lt 0 -and $bothText.IndexOf('stderr-start-') -lt 0 -and $bothText.Contains('stdout обрезан: показан хвост из 14023 B')) {
            Pass ('job logs (оба потока): суммарно ' + $bothText.Length + ' <= 20000, хвост stderr не потерян')
        } else { Fail ('job logs оба: status={0} len={1} out="{2}"' -f $logsBoth.status, $bothText.Length, (Sub $bothText 300)) }
        $logsErr = Invoke-JobStep @{ op = 'logs'; id = $jobId; stream = 'stderr' }
        $errText = [string]$logsErr.output
        if ($logsErr.status -eq 'ok' -and $errText.Length -le 20000 -and $errText.Contains('stderr-start-') -and $errText.Contains('stderr-end')) {
            Pass 'job logs (один поток): бюджет целиком одному потоку'
        } else { Fail ('job logs stderr: status={0} len={1} out="{2}"' -f $logsErr.status, $errText.Length, (Sub $errText 300)) }
        $status = Invoke-JobStep @{ op = 'status'; id = $jobId }
        $statusText = [string]$status.output
        if ($status.status -eq 'ok' -and $statusText.Length -le 6000 -and $statusText.Contains('stdout-end') -and $statusText.IndexOf('stdout-start-') -lt 0) {
            Pass ('job status: сводка ' + $statusText.Length + ' <= 6000 (хвост — половина result-лимита)')
        } else { Fail ('job status: status={0} len={1} out="{2}"' -f $status.status, $statusText.Length, (Sub $statusText 300)) }
        $compactLogs = ConvertTo-CompactTaskResult @{ status = 'ok'; steps = @(@{ action = 'job'; status = 'ok'; output = $bothText }) }
        if ($compactLogs.output.Length -le 6000 -and $compactLogs.output.EndsWith('[обрезано]')) {
            Pass 'job logs в result.output: прежние 6000 с пометкой'
        } else { Fail ('job logs compact: len={0}' -f $compactLogs.output.Length) }
    } catch { Fail ('job limits: ' + $_.Exception.Message) }
    try {
        if ($jobId) {
            $cancel = Invoke-JobStep @{ op = 'cancel'; id = $jobId }
            $after = Get-RelayJobInfo $jobId
            if ($cancel.status -eq 'ok' -and $after.state -eq 'cancelled') { Pass 'job limits: задание отменено после проверки' }
            else { Fail ('job limits cancel: status={0} state={1}' -f $cancel.status, $after.state) }
            Remove-RelayJobDir $jobId
        }
    } catch { Fail ('job limits cancel: ' + $_.Exception.Message) }
}

function Check-Transfer {
    Section 'download: целостность, идемпотентность и очистка'
    $dir = Join-Path $script:TmpRoot 'transfer'
    try {
        if (Test-Path $dir) { Remove-Item $dir -Recurse -Force }
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        $paths = @{}
        $paths['utf8'] = Join-Path $dir 'fixture-utf8.txt'
        [IO.File]::WriteAllBytes($paths['utf8'], ([Text.Encoding]::UTF8.GetPreamble() + [Text.Encoding]::UTF8.GetBytes("привет`r`nмир")))
        $paths['bin'] = Join-Path $dir 'fixture-bin.dat'
        $all = New-Object byte[] 256
        for ($i = 0; $i -lt 256; $i++) { $all[$i] = [byte]$i }
        [IO.File]::WriteAllBytes($paths['bin'], $all)
        $paths['empty'] = Join-Path $dir 'fixture-empty.dat'
        [IO.File]::WriteAllBytes($paths['empty'], (New-Object byte[] 0))
        $fixtures = @{}
        foreach ($kind in @('utf8', 'bin', 'empty')) {
            $f = $paths[$kind]
            $fixtures[$kind] = @{
                path = $f
                size = (Get-Item -LiteralPath $f).Length
                sha256 = (Get-FileHash -Algorithm SHA256 -LiteralPath $f).Hash.ToLowerInvariant()
                bytes = [IO.File]::ReadAllBytes($f)
            }
        }

        # Подменяем только сетевой вызов: байты берём из локальных фикстур.
        $script:DownloadCalls = 0
        $script:DownloadFixture = $paths['utf8']
        $script:DownloadFail = $false
        function Invoke-WebRequest {
            param([string]$Uri, [string]$OutFile, [switch]$UseBasicParsing, [int]$TimeoutSec = 0)
            $script:DownloadCalls++
            if ($script:DownloadFail) { throw 'simulated network error' }
            [IO.File]::Copy($script:DownloadFixture, $OutFile, $true)
        }

        $cases = @(
            @{ kind = 'utf8';  name = 'out-utf8.txt' },
            @{ kind = 'bin';   name = 'out-bin.dat' },
            @{ kind = 'empty'; name = 'out-empty.dat' }
        )
        foreach ($c in $cases) {
            $f = $fixtures[$c.kind]
            $script:DownloadFixture = $f.path
            $target = Join-Path $dir $c.name
            $r = Invoke-RelayDownload @{ url = 'https://example.invalid/f'; path = $target; sha256 = $f.sha256; size = $f.size }
            $got = [IO.File]::ReadAllBytes($target)
            $same = ($got.Length -eq $f.bytes.Length)
            if ($same) { for ($i = 0; $i -lt $got.Length; $i++) { if ($got[$i] -ne $f.bytes[$i]) { $same = $false; break } } }
            if ($r.status -eq 'ok' -and $same -and [int]$r.size -eq $f.size -and $r.sha256 -eq $f.sha256) {
                Pass ('download: побайтово ' + $c.kind + ' (' + $f.size + ' байт)')
            } else { Fail ('download ' + $c.kind + ': status=' + $r.status + ' same=' + $same + ' | ' + $r.output) }
        }

        # Повторная доставка: хеш совпал — сеть не трогается, файл не перезаписывается
        $before = $script:DownloadCalls
        $f = $fixtures['utf8']
        $script:DownloadFixture = $f.path
        $target = Join-Path $dir 'out-utf8.txt'
        $r = Invoke-RelayDownload @{ url = 'https://example.invalid/f'; path = $target; sha256 = $f.sha256; size = $f.size }
        if ($r.status -eq 'ok' -and $r.unchanged -and $script:DownloadCalls -eq $before) {
            Pass 'download: повторная доставка идемпотентна'
        } else { Fail ('download: повтор вызвал загрузку или перезаписал файл (' + $r.status + ')') }

        # Чужой файл: без overwrite не трогаем
        $foreign = Join-Path $dir 'foreign.txt'
        [IO.File]::WriteAllText($foreign, 'foreign-content', (New-Object Text.UTF8Encoding($false)))
        $r = Invoke-RelayDownload @{ url = 'https://example.invalid/f'; path = $foreign; sha256 = $f.sha256; size = $f.size }
        if ($r.status -eq 'error' -and ([IO.File]::ReadAllText($foreign) -eq 'foreign-content')) {
            Pass 'download: чужой файл не перезаписан без overwrite'
        } else { Fail ('download: перезаписал чужой файл (' + $r.status + ')') }

        # overwrite=true с верным хешем — искажений нет
        $r = Invoke-RelayDownload @{ url = 'https://example.invalid/f'; path = $foreign; sha256 = $f.sha256; size = $f.size; overwrite = $true }
        if ($r.status -eq 'ok' -and ([IO.File]::ReadAllBytes($foreign).Length -eq $f.size)) {
            Pass 'download: overwrite=true заменяет файл по проверенному хешу'
        } else { Fail ('download overwrite: ' + $r.status + ' | ' + $r.output) }

        # Несовпадение хеша: цель не создаётся, временный файл убирается
        $badTarget = Join-Path $dir 'bad-hash.dat'
        $r = Invoke-RelayDownload @{ url = 'https://example.invalid/f'; path = $badTarget; sha256 = ('0' * 64); size = $f.size }
        $parts = @(Get-ChildItem $dir -Filter '*.part' -ErrorAction SilentlyContinue)
        if ($r.status -eq 'error' -and -not (Test-Path $badTarget) -and $parts.Count -eq 0 -and $r.output -match 'sha256') {
            Pass 'download: отказ при несовпадении sha256, мусора нет'
        } else { Fail ('download bad hash: ' + $r.status + ' | parts=' + $parts.Count + ' | ' + $r.output) }

        # Сбой сети: чужой .part не трогаем, свой убираем
        $keepPart = Join-Path $dir '.someone-else.part'
        [IO.File]::WriteAllText($keepPart, 'other', (New-Object Text.UTF8Encoding($false)))
        $script:DownloadFail = $true
        $failTarget = Join-Path $dir 'failed.dat'
        $r = Invoke-RelayDownload @{ url = 'https://example.invalid/f'; path = $failTarget; sha256 = $f.sha256 }
        $parts = @(Get-ChildItem $dir -Filter '*.part' -ErrorAction SilentlyContinue)
        if ($r.status -eq 'error' -and -not (Test-Path $failTarget) -and $parts.Count -eq 1 -and $parts[0].Name -eq '.someone-else.part') {
            Pass 'download: сеть упала — свой .part убран, чужой цел'
        } else { Fail ('download fail cleanup: ' + $r.status + ' | parts=' + (@($parts.Name) -join ',')) }
        $script:DownloadFail = $false

        $r1 = Invoke-RelayDownload @{ url = 'http://example.invalid/f'; path = (Join-Path $dir 'x.dat'); sha256 = $f.sha256 }
        $r2 = Invoke-RelayDownload @{ url = 'https://example.invalid/f'; path = (Join-Path $dir 'x.dat'); sha256 = 'zz' }
        if ($r1.status -eq 'error' -and $r2.status -eq 'error') { Pass 'download: отклоняет http и битый sha256' }
        else { Fail 'download: принял http или битый sha256' }
    } catch { Fail ('download tests: ' + $_.Exception.Message) }
    finally {
        Remove-Item Function:Invoke-WebRequest -Force -ErrorAction SilentlyContinue
        try { Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    }
}

function Check-Steps {
    Section 'шаги: сквозной прогон через CLI'
    try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch { }
    if (Test-Path $script:TmpRoot) { Remove-Item $script:TmpRoot -Recurse -Force -ErrorAction SilentlyContinue }

    $r = Invoke-BridgeCli @('task', '-TaskFile', $script:SmokeOk)
    Diag 'task exit' ([string]$r.code)
    Diag 'вывод task' ($r.lines -join ' // ')
    if ($r.code -eq 0) { Pass 'все шаги прошли (exit 0)' }
    else {
        Fail ('прогон шагов вернул ' + $r.code)
        foreach ($line in @($r.lines | Select-Object -Last 25)) { Write-Host ('        ' + $line) -ForegroundColor DarkYellow }
    }
    # маркеры только латиницей: вывод дочернего процесса читается в консольной
    # кодировке, и кириллица в сравнении давала бы ложные провалы
    foreach ($marker in @('host=', '42', 'exec-ok', 'pong', 'echo: ', 'exec-from-json', 'native-stderr-ok', 'multi-stderr-ok')) {
        if ($r.text -match [regex]::Escape($marker)) { Pass ('вывод содержит "' + $marker + '"') }
        else { Fail ('в выводе нет "' + $marker + '"') }
    }

    $utf8File = Join-Path $script:TmpRoot 'out.txt'
    if (Test-Path $utf8File) {
        $text = [IO.File]::ReadAllText($utf8File, [Text.Encoding]::UTF8)
        if ($text -eq 'привет из моста') { Pass 'шаг file: кириллица записана в UTF-8' }
        else { Fail ('шаг file: содержимое "' + $text + '"') }
    } else { Fail 'шаг file: файл не создан' }

    $cpFile = Join-Path $script:TmpRoot 'cp1251.txt'
    if (Test-Path $cpFile) {
        $bytes = [IO.File]::ReadAllBytes($cpFile)
        # windows-1251 для «привет»
        $expected = [byte[]](0xEF, 0xF0, 0xE8, 0xE2, 0xE5, 0xF2)
        $same = ($bytes.Length -eq $expected.Length)
        if ($same) {
            for ($i = 0; $i -lt $expected.Length; $i++) { if ($bytes[$i] -ne $expected[$i]) { $same = $false } }
        }
        if ($same) { Pass 'шаг file: encoding 1251 даёт правильные байты' }
        else { Fail ('шаг file 1251: ' + (($bytes | ForEach-Object { $_.ToString('x2') }) -join ' ')) }
    } else { Fail 'шаг file 1251: файл не создан' }

    $bomFile = Join-Path $script:TmpRoot 'bom.txt'
    if (Test-Path $bomFile) {
        $head = [IO.File]::ReadAllBytes($bomFile)
        # 5.1 читает UTF-8 без BOM в системной кодовой странице: доставленный .ps1
        # с кириллицей не разбирается вовсе. BOM — единственный признак UTF-8 для него.
        $hasBom = ($head.Length -gt 3 -and $head[0] -eq 0xEF -and $head[1] -eq 0xBB -and $head[2] -eq 0xBF)
        if ($hasBom) { Pass 'шаг file: encoding utf8bom ставит BOM' }
        else { Fail ('шаг file utf8bom: первые байты ' + (($head[0..2] | ForEach-Object { $_.ToString('x2') }) -join ' ')) }
    } else { Fail 'шаг file utf8bom: файл не создан' }

    $downloaded = Join-Path $script:TmpRoot 'readme.md'
    if ((Test-Path $downloaded) -and (New-Object IO.FileInfo($downloaded)).Length -gt 100) {
        Pass 'шаг download: файл скачан (' + (New-Object IO.FileInfo($downloaded)).Length + ' байт)'
    } else { Fail 'шаг download: файла нет или он пустой' }
}

function Check-Failure {
    Section 'ошибка шага останавливает задачу'
    $r = Invoke-BridgeCli @('task', '-TaskFile', $script:SmokeBad)
    if ($r.code -ne 0) { Pass ('провальная задача вернула код ' + $r.code) }
    else { Fail 'провальная задача вернула 0' }
    if ($r.text -match 'marker-intentional-error') { Pass 'текст ошибки попал в вывод' }
    else { Fail 'текста ошибки нет в выводе' }
    if ($r.text -notmatch 'marker-third-must-not-run') { Pass 'шаг после ошибки не выполнялся' }
    else { Fail 'мост продолжил работу после ошибки шага' }

    Section 'ненулевой код нативной команды останавливает задачу'
    $r = Invoke-BridgeCli @('task', '-TaskFile', $script:SmokeBadNative)
    if ($r.code -ne 0) { Pass ('провальная задача (native) вернула код ' + $r.code) }
    else { Fail 'провальная задача (native) вернула 0' }
    if ($r.text -match 'marker-native-fail-start') { Pass 'шаг с native-ошибкой начался' }
    else { Fail 'вывода marker-native-fail-start нет' }
    if ($r.text -notmatch 'marker-third-native-must-not-run') { Pass 'шаг после native-ошибки не выполнялся' }
    else { Fail 'мост продолжил работу после native-ошибки' }

    Section 'exit внутри ps не завершает процесс моста'
    $r = Invoke-BridgeCli @('task', '-TaskFile', $script:SmokeIsolation)
    if ($r.code -ne 0) { Pass ('exit 37 вернул задаче ошибку (код ' + $r.code + ')') }
    else { Fail 'exit 37 должен был вернуть ошибку шага' }
    if ($r.text -match 'marker-after-ps-exit') { Pass 'мост жив и выполнил следующий шаг после exit' }
    else { Fail 'exit внутри ps завершил весь процесс моста или оборвал задачу' }
}

function Check-Escaping {
    Section 'сложные строки: кавычки, слеши, переносы, кириллица'
    $r = Invoke-BridgeCli @('task', '-TaskFile', $script:SmokeEscaping)
    Diag 'escaping exit' ([string]$r.code)
    Diag 'вывод escaping' ($r.lines -join ' // ')
    if ($r.code -eq 0) { Pass 'задача экранирования прошла (exit 0)' }
    else {
        Fail ('прогон экранирования вернул ' + $r.code)
        foreach ($line in @($r.lines | Select-Object -Last 25)) { Write-Host ('        ' + $line) -ForegroundColor DarkYellow }
    }
    if ($r.text -match [regex]::Escape('ps-escaping-ok')) { Pass 'ps-шаг вернул маркер' }
    else { Fail 'в выводе нет ps-escaping-ok' }
    # Ожидаемая строка собирается здесь, а не берётся из JSON: если бы в пути
    # потерялся слеш, кавычка или перенос, сравнение провалилось бы.
    $expected = 'it''s "quoted" C:\путь\файл.txt — привет' + [char]10 + 'вторая строка' + [char]9 + 'с табом $$ ; --'
    $escFile = Join-Path $script:TmpRoot 'escaping.txt'
    if (Test-Path $escFile) {
        $text = [IO.File]::ReadAllText($escFile, [Text.Encoding]::UTF8).TrimStart([char]0xFEFF)
        if ($text -ceq $expected) { Pass 'файл: сложная строка совпала символ-в-символ' }
        else { Fail ('файл: содержимое не совпало: ' + ($text -replace "`n", '\n')) }
    } else { Fail 'файл escaping.txt не создан' }
    $hex = -join ([Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes($expected)) | ForEach-Object { $_.ToString('x2') })
    if ($r.text -match [regex]::Escape('py-hash ' + $hex)) { Pass 'python-шаг получил ту же строку' }
    else { Fail ('в выводе нет py-hash ' + $hex) }
}

function Check-JobsCli {
    <# Тот же сценарий, но через CLI и JSON-шаги: проверяем, что новые поля
       шага (onTimeout) и действие 'job' доходят из JSON до моста. Маркеры
       только латиницей — вывод читается в консольной кодировке. #>
    Section 'задания через CLI (JSON-шаги)'
    if (-not (Test-Path $script:SmokeJobs)) { Fail ('нет файла ' + $script:SmokeJobs); return }
    $r = Invoke-BridgeCli @('task', '-TaskFile', $script:SmokeJobs)
    Diag 'jobs exit' ([string]$r.code)
    Diag 'вывод jobs' ($r.lines -join ' // ')
    # первая же строка заканчивается таймаутом, поэтому 'ok' быть не может
    if ($r.code -eq 1) { Pass 'задача с таймаутом вернула 1 (не ok)' }
    else {
        Fail ('задача jobs вернула ' + $r.code)
        foreach ($line in @($r.lines | Select-Object -Last 25)) { Write-Host ('        ' + $line) -ForegroundColor DarkYellow }
    }
    foreach ($marker in @('job-live', 'job job-', 'cancel-me', 'jobs-smoke-ok')) {
        if ($r.text -match [regex]::Escape($marker)) { Pass ('вывод jobs содержит "' + $marker + '"') }
        else { Fail ('в выводе jobs нет "' + $marker + '"') }
    }
}

function Check-Jobs {
    <# Главный сценарий 17.12.2026: долгая команда упирается в таймаут. Раньше
       процесс убивался молча и исход терялся. Теперь шаг обязан вернуть id
       задания, лог должен читаться во время работы, а код возврата — после
       завершения. Проверяем и отмену дерева, и честный 'lost' для задания,
       которое вёл другой процесс. #>
    Section 'фоновые задания: таймаут, логи, ожидание, отмена'
    $script:RemoteExecution = $false
    try {
        $script:JobMeta = @{}
        $script:JobRunners = @{}

        $step = @{ file = 'cmd.exe'; args = @('/c', 'echo job-live & ping -n 6 127.0.0.1 >nul & exit /b 5'); timeout = 1 }
        $r = Invoke-ExecStep $step
        $jobId = ''
        if ($r.job) { $jobId = [string]$r.job }
        if ($r.status -eq 'timeout' -and $jobId) { Pass ('таймаут шага вернул timeout и id ' + $jobId) }
        else { Fail ('таймаут шага: status={0} job={1} output={2}' -f $r.status, $jobId, (Sub $r.output 200)) }
        if ($r.output -notmatch 'продолжает работать') { Fail ('в ответе нет явного «задание продолжает работать»: ' + (Sub $r.output 200)) }

        $info = Get-RelayJobInfo $jobId
        if ($info -and $info.state -eq 'running') { Pass 'после таймаута задание живо' }
        else { Fail ('состояние после таймаута: ' + [string]$info.state) }
        if ($info -and (Get-Process -Id $info.pid -ErrorAction SilentlyContinue)) { Pass ('процесс задания существует (pid ' + $info.pid + ')') }
        else { Fail 'процесса задания нет, хотя состояние running' }

        $logs = Invoke-JobStep @{ op = 'logs'; id = $jobId; tail = 20 }
        if ($logs.status -eq 'ok' -and $logs.output -match 'job-live') { Pass 'лог читается до завершения задания' }
        else { Fail ('лог до завершения: ' + (Sub $logs.output 300)) }

        $wait = Invoke-JobStep @{ op = 'wait'; id = $jobId; timeout = 40 }
        $info = Get-RelayJobInfo $jobId
        if ($info.state -eq 'finished' -and $null -ne $info.exit_code -and [int]$info.exit_code -eq 5) {
            Pass 'ожидание дало код возврата 5'
        } else {
            Fail ('код после ожидания: state={0} exit={1}' -f $info.state, [string]$info.exit_code)
        }
        if ($wait.status -eq 'error') { Pass 'ненулевой код в job wait — error' }
        else { Fail ('job wait с кодом 5 вернул статус ' + $wait.status) }

        # код возврата обязан пережить перезапуск моста: его хранит meta.json
        $metaPath = Join-Path (Get-RelayJobDir $jobId) 'meta.json'
        $saved = Read-Json $metaPath
        if ($saved -and [int]$saved.exit_code -eq 5 -and [string]$saved.state -eq 'finished') {
            Pass 'итог задания записан в meta.json'
        } else { Fail 'meta.json не сохранил код возврата' }

        # отмена: дерево процессов должно умереть, а не только родитель
        $step = @{ file = 'cmd.exe'; args = @('/c', 'echo cancel-me & ping -n 60 127.0.0.1 >nul'); timeout = 1 }
        $r2 = Invoke-ExecStep $step
        $cancelId = ''
        if ($r2.job) { $cancelId = [string]$r2.job }
        $before = Get-RelayJobInfo $cancelId
        $cancel = Invoke-JobStep @{ op = 'cancel'; id = $cancelId }
        $after = Get-RelayJobInfo $cancelId
        if ($cancel.status -eq 'ok' -and $after.state -eq 'cancelled') { Pass 'отмена: состояние cancelled' }
        else { Fail ('отмена: status={0} state={1}' -f $cancel.status, [string]$after.state) }
        if ($before -and -not (Get-Process -Id $before.pid -ErrorAction SilentlyContinue)) { Pass 'отмена: процесса нет' }
        else { Fail 'отмена: процесс остался жив' }
        if ($null -eq $after.exit_code) { Pass 'отмена не выдумывает код возврата' }
        else { Fail ('после отмены записан код ' + [string]$after.exit_code) }

        # onTimeout: kill — прежнее поведение, но остановка подтверждается
        $step = @{ file = 'cmd.exe'; args = @('/c', 'ping -n 60 127.0.0.1 >nul'); timeout = 1; onTimeout = 'kill' }
        $r3 = Invoke-ExecStep $step
        if ($r3.status -eq 'timeout' -and $r3.output -match 'остановлен') { Pass 'onTimeout kill: остановка подтверждена' }
        else { Fail ('onTimeout kill: ' + (Sub $r3.output 300)) }

        # задание, которое вёл другой процесс моста: исход неизвестен
        $orphanId = 'job-20260101-000000-abcd'
        New-Item -ItemType Directory -Path (Get-RelayJobDir $orphanId) -Force | Out-Null
        Write-Json -Path (Join-Path (Get-RelayJobDir $orphanId) 'meta.json') -Object @{
            id = $orphanId; state = 'running'; pid = 999999; started = '2026-01-01T00:00:00.0000000Z'
            command = 'orphan.exe'; action = 'exec'; streams_open = $true
        }
        $orphan = Get-RelayJobInfo $orphanId
        if ($orphan.state -eq 'lost') { Pass 'задание без владельца помечается lost' }
        else { Fail ('задание без владельца: ' + [string]$orphan.state) }
        if ($orphan.note -match 'неизвестен') { Pass 'lost честно говорит, что код неизвестен' }
        else { Fail ('нет пометки о неизвестном коде: ' + [string]$orphan.note) }
        $null = Invoke-JobStep @{ op = 'status'; id = 'last' }
        Remove-RelayJobDir $orphanId

        # короткий шаг не должен оставлять каталог задания
        $r4 = Invoke-ExecStep @{ file = 'cmd.exe'; args = @('/c', 'echo quick-ok') }
        if ($r4.status -eq 'ok' -and $r4.output -match 'quick-ok' -and -not $r4.job) { Pass 'короткий шаг без задания' }
        else { Fail ('короткий шаг: status={0} job={1}' -f $r4.status, [string]$r4.job) }

        Close-RelayJobs
    } catch { Fail ('jobs: ' + $_.Exception.Message) }
}

function Check-Update {
    Section 'обновление: версия, чистка, откат (без сети)'
    try {
        $info = Get-RelayLocalInfo
        if ($info.ok -and $info.version -match '^\d+\.\d+\.\d+$' -and $info.schema -ge 1) {
            Pass ('version.json: ' + $info.version + ', схема ' + $info.schema)
        } else { Fail ('version.json не прочитан: ' + $info.version + ' / ' + $info.schema) }
    } catch { Fail ('version.json: ' + $_.Exception.Message) }

    try {
        $newer = Compare-RelayVersion '0.4.0' '0.3.9'
        $older = Compare-RelayVersion '0.3.9' '0.4.0'
        $same = Compare-RelayVersion '0.4.0' '0.4.0'
        $broken = Compare-RelayVersion 'oops' '0.1.0'
        if ($newer -and -not $older -and -not $same -and -not $broken) { Pass 'сравнение версий' }
        else { Fail ('сравнение версий: newer=' + $newer + ' older=' + $older + ' same=' + $same + ' broken=' + $broken) }
    } catch { Fail ('сравнение версий: ' + $_.Exception.Message) }

    try {
        $ours = (Test-RelayManagedPath 'bridge\jobs.ps1') -and (Test-RelayManagedPath 'start.bat') -and
                (Test-RelayManagedPath 'docs\jobs.md') -and (Test-RelayManagedPath 'plugins\projects\project.ps1')
        $theirs = (Test-RelayManagedPath 'work\job.json') -or (Test-RelayManagedPath 'local\mine.ps1') -or
                  (Test-RelayManagedPath '.git\config') -or (Test-RelayManagedPath 'shots\page.png') -or
                  (Test-RelayManagedPath 'tests\tmp\a.json') -or (Test-RelayManagedPath 'notes.txt')
        if ($ours -and -not $theirs) { Pass 'правило чистки: код да, работа и профиль нет' }
        else { Fail ('правило чистки: ours=' + $ours + ' theirs=' + $theirs) }
    } catch { Fail ('правило чистки: ' + $_.Exception.Message) }

    # настоящая синхронизация: исчезнувшее из репозитория удаляется, чужое живёт
    $sandbox = Join-Path $script:TmpRoot ('upd-' + [guid]::NewGuid().ToString('N'))
    try {
        $from = Join-Path $sandbox 'src'
        $into = Join-Path $sandbox 'dst'
        foreach ($rel in @('bridge\bridge.ps1', 'bridge\update.ps1', 'bridge\jobs.ps1', 'bridge\version.json', 'docs\new.md', 'start.bat', 'plugins\projects\project.ps1')) {
            $path = Join-Path $from $rel
            New-Item -ItemType Directory -Path (Split-Path $path -Parent) -Force | Out-Null
            Set-Content -Path $path -Value 'same' -Encoding ASCII
        }
        foreach ($rel in @('bridge\bridge.ps1', 'bridge\stale.ps1', 'docs\gone.md', 'plugins\gone.md', 'work\job.json', 'local\mine.ps1', 'notes.txt')) {
            $path = Join-Path $into $rel
            New-Item -ItemType Directory -Path (Split-Path $path -Parent) -Force | Out-Null
            Set-Content -Path $path -Value 'same' -Encoding ASCII
        }
        $plan = Sync-RelayCopy -Source $from -Target $into
        if (@($plan.removed).Count -eq 3 -and @($plan.added).Count -eq 6) { Pass ('план обновления: +' + @($plan.added).Count + ' -' + @($plan.removed).Count) }
        else { Fail ('план обновления: added=' + (@($plan.added) -join ',') + ' removed=' + (@($plan.removed) -join ',')) }

        $done = Sync-RelayCopy -Source $from -Target $into -Apply
        $keptWork = Test-Path (Join-Path $into 'work\job.json')
        $keptMine = Test-Path (Join-Path $into 'local\mine.ps1')
        $keptNote = Test-Path (Join-Path $into 'notes.txt')
        $goneStale = -not (Test-Path (Join-Path $into 'bridge\stale.ps1'))
        $goneDocs = -not (Test-Path (Join-Path $into 'docs\gone.md'))
        $gonePlugin = -not (Test-Path (Join-Path $into 'plugins\gone.md'))
        $newPlugin = Test-Path (Join-Path $into 'plugins\projects\project.ps1')
        $newDoc = Test-Path (Join-Path $into 'docs\new.md')
        if ($done.ok -and $keptWork -and $keptMine -and $keptNote -and $goneStale -and $goneDocs -and $newDoc -and $gonePlugin -and $newPlugin) {
            Pass 'синхронизация: лишнее удалено, чужое сохранено (плагины едут)'
        } else {
            Fail ('синхронизация: ok=' + $done.ok + ' work=' + $keptWork + ' local=' + $keptMine + ' notes=' + $keptNote +
                  ' stale=' + $goneStale + ' docs=' + $goneDocs + ' new=' + $newDoc + ' old=' + $gonePlugin + ' plug=' + $newPlugin +
                  ' err=' + $done.error)
        }
        if (-not (Test-RelayManagedPath 'start-work.bat')) { Pass 'обновление не удаляет батники профилей' }
        else { Fail 'start-work.bat попал под чистку обновления' }

        $broken = Sync-RelayCopy -Source (Join-Path $sandbox 'nowhere') -Target $into
        if (-not $broken.ok -and $broken.error) { Pass 'битый архив не применяется' }
        else { Fail 'битый архив принят за хороший' }
    } catch { Fail ('синхронизация: ' + $_.Exception.Message) }
    finally { try { Remove-Item $sandbox -Recurse -Force } catch { } }

    try {
        $backup = Backup-RelayCore
        $restored = Restore-RelayCore
        if ($backup -and $restored.ok -and $restored.version) { Pass ('откат ядра: ' + $restored.version) }
        else { Fail ('откат ядра: backup=' + $backup + ' ok=' + $restored.ok + ' err=' + $restored.error) }
    } catch { Fail ('откат ядра: ' + $_.Exception.Message) }

    try {
        $core = [IO.File]::ReadAllText((Join-Path $RepoRoot 'bridge\bridge.ps1'))
        $upd = [IO.File]::ReadAllText((Join-Path $RepoRoot 'bridge\update.ps1'))
        if ($core -match '\[switch\]\$Force' -and $core -match 'Show-RelayUpdate -Force:\$Force' -and
            $upd -match 'update\.bat force') {
            Pass 'update: -Force подключён к CLI и подсказка соответствует ему'
        } else { Fail 'update: -Force не доходит до CLI или подсказка устарела' }
    } catch { Fail ('update -Force: ' + $_.Exception.Message) }

    # Предохранитель .git не должен блокировать main из-за чужих файлов в папке
    $gitCmd = Get-Command git -ErrorAction SilentlyContinue
    if ($gitCmd) {
        $guardDir = Join-Path $script:TmpRoot ('dirty-' + [guid]::NewGuid().ToString('N'))
        try {
            New-Item -ItemType Directory -Path (Join-Path $guardDir 'bridge') -Force | Out-Null
            $null = & git -C $guardDir -c 'init.defaultBranch=main' init 2>&1
            Set-Content -Path (Join-Path $guardDir 'bridge\version.json') -Value '{}' -Encoding ASCII
            Set-Content -Path (Join-Path $guardDir 'notes.txt') -Value 'x' -Encoding ASCII
            $null = & git -C $guardDir add -A 2>&1
            $null = & git -C $guardDir -c 'user.name=smoke' -c 'user.email=smoke@local' commit -m init 2>&1
            $clean = Test-RelayLocalEdits -Root $guardDir
            # Чужие файлы и батник профиля: обновление их не трогает
            foreach ($rel in @('work\junk.txt', 'local\mine.ps1', 'start-work.bat', 'tests\tmp\a.json')) {
                $path = Join-Path $guardDir $rel
                New-Item -ItemType Directory -Path (Split-Path $path -Parent) -Force | Out-Null
                Set-Content -Path $path -Value 'x' -Encoding ASCII
            }
            $junk = Test-RelayLocalEdits -Root $guardDir
            # Правка в управляемом файле кода: предохранитель обязан сработать
            Set-Content -Path (Join-Path $guardDir 'bridge\version.json') -Value '{"version":"mine"}' -Encoding ASCII
            $dirty = Test-RelayLocalEdits -Root $guardDir
            if (-not $clean.dirty -and -not $junk.dirty -and $dirty.dirty) {
                Pass 'предохранитель .git: чужие файлы не блокируют, правка кода блокирует'
            } else {
                Fail ('предохранитель .git: clean=' + $clean.dirty + ' junk=' + $junk.dirty + ' dirty=' + $dirty.dirty +
                      ' note=' + $dirty.note)
            }
        } catch { Fail ('предохранитель .git: ' + $_.Exception.Message) }
        finally { try { Remove-Item $guardDir -Recurse -Force -ErrorAction SilentlyContinue } catch { } }
    } else { Pass 'git не найден: проверка предохранителя .git пропущена' }

    $startBat = Join-Path $RepoRoot 'start.bat'
    if (Test-Path $startBat) {
        $bat = [IO.File]::ReadAllText($startBat)
        if ($bat -match 'bridge\\bridge\.ps1" auto' -and $bat -match ':repair' -and $bat -match ' restore') {
            Pass 'start.bat: проверяет обновление и умеет откат'
        } else { Fail 'start.bat не проверяет обновление или не умеет откат' }
    } else { Fail 'нет start.bat' }
}

function Check-Schema {
    Section 'схема БД (без сети)'
    try {
        $oldest = @{ db = 0; need = 2; known = $true; ok = $false; files = 'db/channel.sql, затем db/multi-pc.sql'; note = ''; at = '' }
        $text = Format-RelaySchemaState $oldest
        if ($text -match 'db/channel.sql' -and $text -match 'из 2') { Pass ('схемы нет: ' + $text) }
        else { Fail ('схемы нет: ' + $text) }

        $behind = @{ db = 1; need = 2; known = $true; ok = $false; files = 'db/multi-pc.sql'; note = ''; at = '' }
        $text = Format-RelaySchemaState $behind
        if ($text -match 'db/multi-pc.sql' -and $text -match 'из 2') { Pass ('схема отстала: ' + $text) }
        else { Fail ('схема отстала: ' + $text) }

        $fresh = @{ db = 2; need = 2; known = $true; ok = $true; files = ''; note = ''; at = '' }
        $text = Format-RelaySchemaState $fresh
        if ($text -match 'совпадает') { Pass ('схема совпадает: ' + $text) }
        else { Fail ('схема совпадает: ' + $text) }

        $unknown = @{ db = -1; need = 2; known = $false; ok = $false; files = ''; note = 'нет сети'; at = '' }
        $text = Format-RelaySchemaState $unknown
        if ($text -match 'не проверена' -and $text -match 'нет сети') { Pass ('неизвестность не выдаётся за ответ: ' + $text) }
        else { Fail ('неизвестность выдана за ответ: ' + $text) }

        $state = Get-RelaySchemaState
        if ($state.need -ge 1 -and -not $state.ok) { Pass ('нужная схема известна: ' + $state.need) }
        else { Fail ('нужная схема не определена: ' + $state.need) }
    } catch { Fail ('схема: ' + $_.Exception.Message) }
}

function Check-ProjectPlugin {
    Section 'плагин projects: git-инструмент (локально, без сети)'
    $pluginDir = Join-Path $RepoRoot 'plugins\projects'
    $pluginPath = Join-Path $pluginDir 'project.ps1'
    if (-not (Test-Path $pluginPath)) { Fail 'нет plugins\projects\project.ps1'; return }
    try { . $pluginPath } catch { Fail ('плагин не подключился: ' + $_.Exception.Message); return }
    # В мосте Reply и Get-PluginDir плагин получает как свои собственные функции
    # (Import-Plugins собирает для него модуль), контекст — $script:PluginContext.
    # Здесь файл подключён напрямую, поэтому берём те же функции из ядра: так
    # проверяется настоящий контракт, а не его копия в тесте.
    foreach ($hostFn in @('Reply', 'Get-PluginDir')) {
        if (-not (Get-Command $hostFn -ErrorAction SilentlyContinue)) { Fail ('плагину нечем ответить: в ядре нет ' + $hostFn); return }
    }
    $script:PluginContext = @{ id = 'projects'; dir = $pluginDir }

    $manifest = Get-RelayManifest
    $want = @('project_register', 'project_sync', 'project_status', 'project_list', 'project_forget')
    $missing = @($want | Where-Object { @($manifest.actions) -notcontains $_ })
    if ($manifest.api -eq 1 -and $missing.Count -eq 0) { Pass ('манифест: ' + (@($manifest.actions) -join ', ')) }
    else { Fail ('манифест: api=' + $manifest.api + ' нет: ' + ($missing -join ',')) }

    $badName = Invoke-RelayStep ([pscustomobject]@{ action = 'project_register'; name = 'плохое имя'; repo = 'https://example.com/a.git'; dir = 'C:\work\a' })
    $badRepo = Invoke-RelayStep ([pscustomobject]@{ action = 'project_register'; name = 'smoke-ssh'; repo = 'git@github.com:a/b.git'; dir = 'C:\work\b' })
    $badDir = Invoke-RelayStep ([pscustomobject]@{ action = 'project_register'; name = 'smoke-rel'; repo = 'https://example.com/a.git'; dir = 'relative\path' })
    if ($badName.status -eq 'error' -and $badRepo.status -eq 'error' -and $badDir.status -eq 'error') { Pass 'register: отклоняет ssh, кривое имя и относительный путь' }
    else { Fail ('register: name=' + $badName.status + ' repo=' + $badRepo.status + ' dir=' + $badDir.status) }

    $git = Get-Command git -ErrorAction SilentlyContinue
    if (-not $git) { Fail 'git не найден: project_sync не проверить'; return }

    $sandbox = Join-Path $script:TmpRoot ('prj-' + [guid]::NewGuid().ToString('N'))
    $savedRegistry = $env:RELAY_PROJECTS_FILE
    function Invoke-TestGit {
        param([string[]]$TestArgs)
        $out = @(& git @TestArgs 2>&1)
        $code = $LASTEXITCODE
        $lines = @()
        foreach ($line in $out) { $lines += [string]$line }
        return @{ code = $code; text = ($lines -join "`n") }
    }
    $person = @('-c', 'user.name=smoke', '-c', 'user.email=smoke@local')
    try {
        New-Item -ItemType Directory -Path $sandbox -Force | Out-Null
        $env:RELAY_PROJECTS_FILE = Join-Path $sandbox 'projects.json'
        $seed = Join-Path $sandbox 'seed'
        $bare = Join-Path $sandbox 'origin.git'
        $work = Join-Path $sandbox 'work'
        New-Item -ItemType Directory -Path $seed -Force | Out-Null
        Set-Content -Path (Join-Path $seed 'keep.txt') -Value 'one' -Encoding ASCII
        Set-Content -Path (Join-Path $seed 'old.txt') -Value 'bye' -Encoding ASCII
        $null = Invoke-TestGit (@('-c', 'init.defaultBranch=main', 'init', $seed))
        $null = Invoke-TestGit (@('-C', $seed, 'add', '-A'))
        $null = Invoke-TestGit ($person + @('-C', $seed, 'commit', '-m', 'first'))
        $null = Invoke-TestGit (@('-c', 'init.defaultBranch=main', 'init', '--bare', $bare))
        $null = Invoke-TestGit (@('-C', $seed, 'remote', 'add', 'origin', $bare))
        $push = Invoke-TestGit (@('-C', $seed, 'push', 'origin', 'main'))
        $firstHead = (Invoke-TestGit (@('-C', $seed, 'rev-parse', 'HEAD'))).text.Trim()
        if ($push.code -ne 0 -or -not $firstHead) { Fail ('git push: ' + $push.text); return }

        $url = 'file:///' + ($bare -replace '\\', '/')
        $reg = Invoke-RelayStep ([pscustomobject]@{ action = 'project_register'; name = 'smoke'; repo = $url; dir = $work; branch = 'main' })
        if ($reg.status -eq 'ok') { Pass ('register: ' + $reg.output) } else { Fail ('register: ' + $reg.output) }

        $sync = Invoke-RelayStep ([pscustomobject]@{ action = 'project_sync'; name = 'smoke' })
        $both = (Test-Path (Join-Path $work 'keep.txt')) -and (Test-Path (Join-Path $work 'old.txt'))
        if ($sync.status -eq 'ok' -and [string]$sync.head -eq $firstHead -and $both) { Pass ('sync: клон на ' + $firstHead.Substring(0, 8)) }
        else { Fail ('sync: status=' + $sync.status + ' head=' + $sync.head + ' want=' + $firstHead + ' files=' + $both + ' | ' + $sync.output) }

        Remove-Item (Join-Path $seed 'old.txt') -Force
        Set-Content -Path (Join-Path $seed 'new.txt') -Value 'two' -Encoding ASCII
        Set-Content -Path (Join-Path $seed 'keep.txt') -Value 'changed' -Encoding ASCII
        $null = Invoke-TestGit (@('-C', $seed, 'add', '-A'))
        $null = Invoke-TestGit ($person + @('-C', $seed, 'commit', '-m', 'second'))
        $null = Invoke-TestGit (@('-C', $seed, 'push', 'origin', 'main'))
        $secondHead = (Invoke-TestGit (@('-C', $seed, 'rev-parse', 'HEAD'))).text.Trim()

        $sync2 = Invoke-RelayStep ([pscustomobject]@{ action = 'project_sync'; name = 'smoke' })
        $gone = -not (Test-Path (Join-Path $work 'old.txt'))
        $came = Test-Path (Join-Path $work 'new.txt')
        $body = ((Get-Content (Join-Path $work 'keep.txt') -Raw) -replace "`r?`n", '').Trim()
        if ($sync2.status -eq 'ok' -and [string]$sync2.head -eq $secondHead -and $gone -and $came -and $body -eq 'changed') {
            Pass 'sync: удалённый в репозитории файл удалён в копии'
        } else {
            Fail ('sync#2: status=' + $sync2.status + ' head=' + $sync2.head + ' want=' + $secondHead + ' gone=' + $gone + ' came=' + $came + ' body=' + $body)
        }

        Set-Content -Path (Join-Path $work 'keep.txt') -Value 'local edit' -Encoding ASCII
        $sync3 = Invoke-RelayStep ([pscustomobject]@{ action = 'project_sync'; name = 'smoke' })
        $still = ((Get-Content (Join-Path $work 'keep.txt') -Raw) -replace "`r?`n", '').Trim()
        if ($sync3.status -eq 'ok' -and $sync3.dirty -and [string]$sync3.head -eq $secondHead -and $still -eq 'local edit') {
            Pass 'локальные правки: обновление не выполнено, ничего не потеряно'
        } else { Fail ('dirty: status=' + $sync3.status + ' dirty=' + $sync3.dirty + ' body=' + $still) }

        $sync4 = Invoke-RelayStep ([pscustomobject]@{ action = 'project_sync'; name = 'smoke'; force = $true })
        $restored = ((Get-Content (Join-Path $work 'keep.txt') -Raw) -replace "`r?`n", '').Trim()
        if ($sync4.status -eq 'ok' -and -not $sync4.dirty -and $restored -eq 'changed') { Pass 'force: правки перезаписаны коммитом' }
        else { Fail ('force: status=' + $sync4.status + ' dirty=' + $sync4.dirty + ' body=' + $restored) }

        $null = Invoke-TestGit (@('-C', $seed, 'checkout', '-b', 'feature'))
        Set-Content -Path (Join-Path $seed 'feature.txt') -Value 'wip' -Encoding ASCII
        $null = Invoke-TestGit (@('-C', $seed, 'add', '-A'))
        $null = Invoke-TestGit ($person + @('-C', $seed, 'commit', '-m', 'feature'))
        $null = Invoke-TestGit (@('-C', $seed, 'push', 'origin', 'feature'))
        $featureHead = (Invoke-TestGit (@('-C', $seed, 'rev-parse', 'HEAD'))).text.Trim()
        $sync5 = Invoke-RelayStep ([pscustomobject]@{ action = 'project_sync'; name = 'smoke'; ref = 'feature' })
        $wip = Test-Path (Join-Path $work 'feature.txt')
        if ($sync5.status -eq 'ok' -and $sync5.detached -and [string]$sync5.head -eq $featureHead -and $wip) {
            Pass 'ref=feature: detached HEAD на несмерженной ветке'
        } else { Fail ('ref: status=' + $sync5.status + ' detached=' + $sync5.detached + ' head=' + $sync5.head + ' file=' + $wip + ' | ' + $sync5.output) }

        $status = Invoke-RelayStep ([pscustomobject]@{ action = 'project_status'; name = 'smoke' })
        $list = Invoke-RelayStep ([pscustomobject]@{ action = 'project_list' })
        if ($status.status -eq 'ok' -and [string]$status.head -eq $featureHead -and $list.status -eq 'ok' -and @($list.projects).Count -eq 1) {
            Pass ('status: ' + $status.output)
        } else { Fail ('status/list: ' + $status.output + ' | ' + $list.output) }

        $forget = Invoke-RelayStep ([pscustomobject]@{ action = 'project_forget'; name = 'smoke' })
        $again = Invoke-RelayStep ([pscustomobject]@{ action = 'project_status'; name = 'smoke' })
        $kept = Test-Path (Join-Path $work 'keep.txt')
        if ($forget.status -eq 'ok' -and $again.status -eq 'error' -and $kept) { Pass 'forget: запись убрана, папка цела' }
        else { Fail ('forget: ' + $forget.status + ' again=' + $again.status + ' kept=' + $kept) }
    } catch {
        Fail ('projects: ' + $_.Exception.Message)
    } finally {
        if ($null -eq $savedRegistry) { Remove-Item Env:RELAY_PROJECTS_FILE -ErrorAction SilentlyContinue }
        else { $env:RELAY_PROJECTS_FILE = $savedRegistry }
        try { Remove-Item $sandbox -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    }
}

function Check-Cli {
    Section 'CLI'
    foreach ($mode in @('plugins', 'status', 'stop')) {
        $r = Invoke-BridgeCli @($mode)
        if ($r.code -eq 0) { Pass ($mode + ' -> 0') }
        else { Fail ('{0} -> {1} | {2}' -f $mode, $r.code, ((@($r.lines) | Select-Object -Last 6) -join ' | ')) }
    }
    $r = Invoke-BridgeCli @('status', '-All')
    if ($r.code -eq 0 -and $r.text -match 'профиль:') { Pass 'status -All -> 0' }
    else { Fail ('status -All -> {0} | {1}' -f $r.code, ((@($r.lines) | Select-Object -Last 6) -join ' | ')) }
    $r = Invoke-BridgeCli @('profile-add', '-Profile', 'bad name')
    if ($r.code -ne 0) { Pass 'profile-add: неверное имя отклонено' }
    else { Fail 'profile-add принял неверное имя' }
}

function Check-Shot {
    Section 'снимок экрана'
    $shotFile = Join-Path $RepoRoot 'tools\shot.ps1'
    if (-not (Test-Path $shotFile)) { Fail 'нет tools\shot.ps1'; return }
    # -SelfTest: без экрана и без сети. Проверяем то, что ломается чаще всего —
    # что файл вообще читается (BOM/AMSI) и что сборки грузятся reflection-ом.
    $hostExe = (Get-Process -Id $PID).Path
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $shotFile -SelfTest 2>&1 | Out-String
    if ($LASTEXITCODE -eq 0 -and $out -match 'selftest ok') {
        Pass 'shot.ps1 -SelfTest'
    } else {
        Fail ('shot.ps1 -SelfTest: код ' + $LASTEXITCODE + ' | ' + (Sub $out 300))
    }
}

Write-Host ''
Write-Host ('  relay - smoke on ' + $PSVersionTable.PSVersion + ' / ' + [Environment]::OSVersion.VersionString) -ForegroundColor White
Write-Host ('::notice title=win_smoke::start: PowerShell {0} / {1}' -f $PSVersionTable.PSVersion, [Environment]::OSVersion.VersionString)

# значения, которые ядро ожидает увидеть в $script: — без них функции не работают
$script:HomeDir = Join-Path $env:TEMP ('relay-smoke-' + [guid]::NewGuid().ToString('N'))
$script:RepoDir = $RepoRoot
$script:LogDir = Join-Path $script:HomeDir 'logs'
$script:LogFile = Join-Path $script:LogDir 'bridge.log'
$script:ConfigFile = Join-Path $script:HomeDir 'config.json'
$script:TokenFile = Join-Path $script:HomeDir 'channel.token'
$script:SessionFile = Join-Path $script:HomeDir 'session.json'
$script:MigratedFile = Join-Path $script:HomeDir 'migrated.flag'
$script:ProfileName = 'default'
$script:ProfilesRoot = Join-Path (Join-Path $env:USERPROFILE 'relay') 'profiles'
$script:MutexName = 'relay-agent'
$script:MaxOutput = 6000
$script:MaxStepOutput = 20000
$script:Quiet = $true
$script:HostId = $env:COMPUTERNAME
$script:Plugins = @()
$script:PluginContext = $null
$script:CurrentTaskId = ''
$script:PollSecs = 2
$script:Token = ''
$script:Channel = $null
$script:Stop = $false
$script:RemoteExecution = $false
$script:RelayVersion = 'smoke'
$script:SchemaNeed = 2
$script:SchemaState = $null
$script:LocalInfo = @{ version = 'smoke'; schema = 2; released = ''; ok = $false }
$env:RELAY_UPDATE = '0'
$script:Code = 1

try {
    if ($PSVersionTable.PSVersion.Major -lt 5) { Fail 'нужен PowerShell 5.1 или новее' }

    Check-Syntax
    Check-Bats

    Section 'функции ядра'
    if (-not (Test-Path $script:HomeDir)) { New-Item -ItemType Directory -Path $script:HomeDir -Force | Out-Null }
    $defs = @(Get-BridgeFunctionAst)
    if ($defs.Count -lt 30) {
        Fail ('в bridge.ps1 найдено только {0} функций — файл не разобрался' -f $defs.Count)
    } else {
        Pass ('функций в ядре: ' + $defs.Count)
        foreach ($def in $defs) {
            # точка в начале: подключение в области видимости скрипта
            try { . ([scriptblock]::Create($def.Extent.Text)) }
            catch { Fail ('не загрузилась функция {0}: {1}' -f $def.Name, $_.Exception.Message) }
        }
        . (Join-Path $RepoRoot 'bridge/update.ps1')
        . (Join-Path $RepoRoot 'bridge/profiles.ps1')
        . (Join-Path $RepoRoot 'bridge/hosts.ps1')
        . (Join-Path $RepoRoot 'bridge/child.ps1')
        . (Join-Path $RepoRoot 'bridge/jobs.ps1')
        . (Join-Path $RepoRoot 'bridge/transport.ps1')
        . (Join-Path $RepoRoot 'bridge/transfer.ps1')
        Check-Computers
        Check-Profiles
        Check-StepOutputLimits
        Check-StepLogProtection
        Check-JobOutputLimits
        Check-Transfer
        Check-CoreFunctions
        Check-Update
        Check-Schema
        Check-ProjectPlugin
    }

    Check-Steps
    Check-Escaping
    Check-Jobs
    Check-JobsCli
    Check-Failure
    Check-Cli
    Check-Shot

    Write-Host ''
    $total = $script:Passed + $script:Failed
    if ($script:Failed -gt 0) {
        Write-Host ('  ПРОВАЛОВ: {0} из {1}' -f $script:Failed, $total) -ForegroundColor Red
        $agg = 'провалов {0} из {1} :: {2}' -f $script:Failed, $total, ($script:FailureList -join ' ;; ')
        if ($script:DiagList.Count -gt 0) { $agg = $agg + ' ;; ' + ($script:DiagList -join ' ;; ') }
        Write-Host ('::error title=win_smoke::' + (Sub $agg 6000))
    } else {
        Write-Host ('  всё чисто: {0} проверок' -f $script:Passed) -ForegroundColor Green
        $note = 'всё чисто: {0} проверок' -f $script:Passed
        if ($script:DiagList.Count -gt 0) { $note = $note + ' ;; ' + ($script:DiagList -join ' ;; ') }
        Write-Host ('::notice title=win_smoke::' + (Sub $note 3000))
        $script:Code = 0
    }
} catch {
    Write-Host ''
    Write-Host '  НЕОЖИДАННАЯ ОШИБКА ТЕСТА' -ForegroundColor Red
    Write-Host $_.InvocationInfo.PositionMessage -ForegroundColor DarkYellow
    Write-Host $_.ScriptStackTrace -ForegroundColor DarkYellow
    $flat = (([string]$_.Exception.Message + ' @ ' + [string]$_.InvocationInfo.PositionMessage) -replace "`r?`n", ' | ')
    if ($script:FailureList.Count -gt 0) { $flat = $flat + ' || до падения: ' + ($script:FailureList -join ' ;; ') }
    Write-Host ('::error title=win_smoke-crash::' + (Sub $flat 6000))
    $script:Code = 1
}

exit $script:Code
