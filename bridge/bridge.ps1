#Requires -Version 5.1
<#
    relay — мост между песочницей (ассистентом) и этим компьютером.

    Задача моста одна: держать канал и выполнять шаги. Он ничего не знает о
    конкретных программах. Всё, что специфично для задачи, подключается
    плагином из другого репозитория (слой 3), а разовые последовательности
    команд приходят как данные — JSON-шаги в очереди (слой 4).

    Что умеет (слой 2, заморожен — новые возможности не добавляются сюда):
      ps        выполнить код PowerShell
      python    выполнить код/файл Python
      exec      запустить программу, с таймаутом и кодом возврата
      download  скачать файл по URL
      file      записать файл на ПК (из канала или из текста шага)
      pull      отдать файл с ПК в канал
      update    обновить код моста и перезапуститься
      job       управлять фоновым заданием (status/logs/wait/cancel/list)

    Сессия, а не служба: мост живёт, только пока открыто это окно. Закрыл окно
    или Ctrl+C — задачи больше не берутся. Ничего не стартует при входе в
    Windows, сторожевых задач и скрытых процессов нет. Сервер тоже это
    проверяет: relay_claim не выдаёт работу ПК, который не подтвердил себя
    запросом за последние 90 секунд.

    Кодировка: файл хранится в git как UTF-8 с BOM и CRLF. Иначе PowerShell 5.1
    читает его как ANSI, и кириллица ломает парсер.
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet('setup', 'run', 'stop', 'status', 'selftest', 'update', 'auto', 'restore', 'plugins', 'task', 'profile-add')]
    [string]$Mode = 'setup',

    # режим task: путь к локальному JSON с шагами (проверка без канала)
    [string]$TaskFile = '',

    # профиль = отдельный канал Supabase на этом ПК (по умолчанию RELAY_PROFILE)
    [string]$Profile = '',

    # меньше вывода в консоль (файл-лог пишется всегда)
    [switch]$Quiet,

    # для status и stop: обработать все профили сразу
    [switch]$All,

    # для update: применить main, даже если в .git есть локальные правки
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch { }

$script:RelayVersion = ''   # заполняется из bridge/version.json ниже
$script:MaxOutput    = 6000    # прежний предел result.output: компактный ответ вызывающей стороне и локальный steps[].output
$script:MaxStepOutput = 20000 # предел журнала relay_steps: relay_step в БД режет left(...,20000) в db/channel.sql и db/multi-pc.sql

# корень рабочей копии = родитель каталога bridge
$script:RepoDir = $PSScriptRoot
if ($script:RepoDir) { $script:RepoDir = Split-Path -Parent $script:RepoDir }
if (-not $script:RepoDir) { $script:RepoDir = (Get-Location).Path }

. (Join-Path $PSScriptRoot 'profiles.ps1')
if (-not $Profile) { $Profile = [string]$env:RELAY_PROFILE }
$null = Initialize-RelayProfile $Profile

$script:HostId  = $env:COMPUTERNAME
if (-not $script:HostId) { try { $script:HostId = [Environment]::MachineName } catch { $script:HostId = 'unknown' } }

$script:Channel  = $null      # @{ url; key; enroll_code }
$script:Token    = ''
$script:Plugins  = @()
$script:PollSecs = 2
$script:Stop     = $false
$script:Mutex    = $null
$script:Quiet    = [bool]$Quiet
$script:CurrentTaskId = ''
$script:CurrentStepTitle = ''
$script:RemoteExecution = $false
$script:CancelKey = $null
$script:PluginContext = $null

# update.ps1 подключается первым: версия кода и требуемая схема БД живут в
# bridge/version.json, а не в константе — иначе они расходятся с репозиторием.
. (Join-Path $PSScriptRoot 'update.ps1')
$script:LocalInfo    = Get-RelayLocalInfo
$script:RelayVersion = [string]$script:LocalInfo.version
$script:SchemaNeed   = [int]$script:LocalInfo.schema
$script:SchemaState  = $null

. (Join-Path $PSScriptRoot 'hosts.ps1')
. (Join-Path $PSScriptRoot 'child.ps1')
. (Join-Path $PSScriptRoot 'jobs.ps1')
. (Join-Path $PSScriptRoot 'transport.ps1')
. (Join-Path $PSScriptRoot 'transfer.ps1')

# ---------------------------------------------------------------- console ----
function Say {
    param([string]$Text, [string]$Color = 'Gray')
    if ($script:Quiet -and $Color -eq 'DarkGray') { return }
    Write-Host $Text -ForegroundColor $Color
}
function Ok($t)    { Say "  [ok]   $t" 'Green' }
function Warn($t)  { Say "  [!]    $t" 'Yellow' }
function Err($t)   { Say "  [x]    $t" 'Red' }
function Head($t)  { Write-Host ''; Say "  === $t" 'Cyan' }
function Dim($t)   { Say "  $t" 'DarkGray' }

function Log {
    param([string]$Message, [string]$Level = 'info')
    try {
        if (-not (Test-Path $script:LogDir)) { New-Item -ItemType Directory -Path $script:LogDir -Force | Out-Null }
        $line = '{0}  [{1}]  {2}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Level, $Message
        Add-Content -Path $script:LogFile -Value $line -Encoding UTF8
    } catch { }
}

# ------------------------------------------------------------------ файлы ----
function Write-Text {
    <# Запись файла в профиле. Два подводных камня Windows:
       1) файл с атрибутом Hidden нельзя открыть через WriteAllText — «отказано в
          доступе», поэтому сначала снимаем атрибут;
       2) файл может быть открыт на чтение другим процессом — не открываем его
          монопольно. #>
    param([string]$Path, [string]$Text, [switch]$Hidden, [switch]$Bom)
    $dir = Split-Path $Path -Parent
    if ($dir -and -not [IO.Directory]::Exists($dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    if ($null -eq $Text) { $Text = '' }
    if ([IO.File]::Exists($Path)) {
        try { [IO.File]::SetAttributes($Path, [IO.FileAttributes]::Normal) } catch { }
    }
    # GetBytes() BOM не добавляет никогда, а у UTF8Encoding($false) и GetPreamble()
    # пустой: признак UTF-8 берём у статического UTF8, иначе BOM не появится вовсе.
    $bytes = (New-Object Text.UTF8Encoding($false)).GetBytes($Text)
    if ($Bom) { $bytes = [byte[]]([Text.Encoding]::UTF8.GetPreamble() + $bytes) }
    $fs = New-Object IO.FileStream($Path, [IO.FileMode]::Create, [IO.FileAccess]::Write, [IO.FileShare]::ReadWrite)
    try { $fs.Write($bytes, 0, $bytes.Length) } finally { $fs.Dispose() }
    if ($Hidden) {
        try { [IO.File]::SetAttributes($Path, [IO.FileAttributes]::Hidden) } catch { }
    }
}

function Write-Bytes {
    param([string]$Path, [byte[]]$Bytes)
    $dir = Split-Path $Path -Parent
    if ($dir -and -not [IO.Directory]::Exists($dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    if ([IO.File]::Exists($Path)) {
        try { [IO.File]::SetAttributes($Path, [IO.FileAttributes]::Normal) } catch { }
    }
    [IO.File]::WriteAllBytes($Path, $Bytes)
}

function Read-Text {
    param([string]$Path)
    if (-not $Path) { return '' }
    if (-not [IO.File]::Exists($Path)) { return '' }
    try { return [IO.File]::ReadAllText($Path, [Text.Encoding]::UTF8) } catch { return '' }
}

function Write-Json {
    param([string]$Path, $Object, [switch]$Hidden)
    Write-Text -Path $Path -Text ($Object | ConvertTo-Json -Depth 20) -Hidden:$Hidden
}

function Out-Text {
    <# Вывод в текст. Отдельная функция, потому что ($null | Out-String).TrimEnd()
       падает с "cannot call a method on a null-valued expression": если команда
       ничего не написала, выражения просто нет. #>
    param($Value)
    if ($null -eq $Value) { return '' }
    $text = ($Value | Out-String -Width 220)
    if ($null -eq $text) { return '' }
    return ([string]$text).TrimEnd()
}

function Read-Json {
    param([string]$Path)
    $text = Read-Text $Path
    if (-not $text.Trim()) { return $null }
    try { return ($text | ConvertFrom-Json) } catch { return $null }
}

# ------------------------------------------------------------- окружение -----
function Test-HomeWritable {
    if (-not [IO.Directory]::Exists($script:HomeDir)) {
        try { New-Item -ItemType Directory -Path $script:HomeDir -Force | Out-Null } catch { return $false }
    }
    $probe = Join-Path $script:HomeDir ('.probe-' + [guid]::NewGuid().ToString('N'))
    try {
        [IO.File]::WriteAllText($probe, 'ok')
        [IO.File]::Delete($probe)
        return $true
    } catch { return $false }
}

function Repair-HomeAcl {
    <# Каталог мог достаться от запуска с повышенными правами. Возвращаем себе
       владение и полный доступ. Не получилось — говорим, что удалить. #>
    $who = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    try { & icacls $script:HomeDir /grant ('*' + $who + ':(OI)(CI)F') /T /C /Q 2>&1 | Out-Null } catch { }
    try { & takeown /F $script:HomeDir /R /D Y 2>&1 | Out-Null } catch { }
    if (-not (Test-HomeWritable)) {
        Err "каталог $script:HomeDir недоступен на запись"
        Dim 'удали его и запусти start.bat снова'
        return $false
    }
    return $true
}

function Test-Elevated {
    try {
        $id = [Security.Principal.WindowsIdentity]::GetCurrent()
        return (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole(
            [Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch { return $false }
}

# ----------------------------------------------------------------- канал -----
function ConvertTo-ChannelUrl {
    <# Панель Supabase отдаёт URL с хвостом /rest/v1/ — его отбрасываем: мост сам
       добавляет /rest/v1/rpc/<fn>. Пользователь копирует адрес из панели и не
       обязан знать, что именно нужно мосту. #>
    param([string]$Address)
    $text = ([string]$Address).Trim()
    if (-not $text) { return '' }
    $text = $text.Trim('"')
    $text = $text.Trim("'")
    $text = $text -replace '/+$', ''
    $text = $text -replace '(?i)/rest/v1$', ''
    $text = $text -replace '(?i)/rest$', ''
    $text = $text -replace '/+$', ''
    if ($text -notmatch '(?i)^https://[a-z0-9-]+\.supabase\.co$') { return '' }
    return $text
}

function Get-Channel {
    <# Настройки принадлежат пользователю и живут вне репозитория. Публичный
       publishable key даёт только разрешённые RPC; service_role здесь запрещён. #>
    if ($script:Channel) { return $script:Channel }
    $doc = Read-Json $script:ConfigFile
    if (-not $doc -or -not $doc.channel_url -or -not $doc.channel_key) {
        throw ('не настроен Supabase: запусти start.bat для профиля ' + $script:ProfileName + ' и укажи URL и publishable key')
    }
    $url = ConvertTo-ChannelUrl ([string]$doc.channel_url)
    if (-not $url) {
        throw ('в config.json неверный channel_url: нужен https://<project-ref>.supabase.co, а не ' + [string]$doc.channel_url)
    }
    $script:Channel = @{
        url         = $url
        key         = [string]$doc.channel_key
        enroll_code = ''
    }
    return $script:Channel
}

function Set-ChannelConfig {
    <# Первый запуск спрашивает credentials проекта пользователя и сохраняет их
       только в %USERPROFILE%\relay\config.json, никогда не в репозитории. #>
    $existing = Read-Json $script:ConfigFile
    if ($existing -and $existing.channel_url -and $existing.channel_key) { return }
    if ($script:Quiet) { throw 'нет локальной конфигурации Supabase; запусти start.bat интерактивно' }
    Head ('Настройка Supabase для профиля ' + $script:ProfileName)
    Say '  В Supabase открой Project Settings -> API и скопируй Project URL'
    Say '  и publishable key (sb_publishable_...). Не используй secret/service_role.'
    Say '  Адрес можно вставлять как есть: хвост /rest/v1/ отбрасывается автоматически.'
    $typed = (Read-Host '  Project URL').Trim()
    $url = ConvertTo-ChannelUrl $typed
    if (-not $url) {
        throw 'ожидался URL вида https://<project-ref>.supabase.co (адрес с /rest/v1/ тоже подходит)'
    }
    if ($url -ne $typed.TrimEnd('/')) {
        Dim ('  использован адрес ' + $url + ': /rest/v1 мост добавляет сам')
    }
    $key = (Read-Host '  Publishable key (sb_publishable_...)').Trim()
    if ($key -notmatch '^sb_publishable_[A-Za-z0-9_-]+$') {
        throw 'ожидался publishable key с префиксом sb_publishable_; secret/service_role использовать нельзя'
    }
    $cfg = @{}
    if ($existing) {
        foreach ($prop in $existing.PSObject.Properties) { $cfg[$prop.Name] = $prop.Value }
    }
    [void]$cfg.Remove('channel')
    [void]$cfg.Remove('project')
    $cfg['channel_url'] = $url
    $cfg['channel_key'] = $key
    Write-Json -Path $script:ConfigFile -Object $cfg
    $script:Channel = $null
    Ok 'параметры Supabase сохранены только на этом компьютере'
}

function Invoke-Rpc {
    <# Один вызов PostgREST: POST /rest/v1/rpc/<fn>. Тело шлём байтами UTF-8:
       Invoke-RestMethod в PowerShell 5.1 кодирует строку как ASCII и ломает
       кириллицу. #>
    param([string]$Fn, [hashtable]$Body)
    $ch = Get-Channel
    $uri = $ch.url + '/rest/v1/rpc/' + $Fn
    $json = ConvertTo-Json -InputObject $Body -Depth 20 -Compress
    $json = ConvertTo-RelaySafeJson $json
    $bytes = [Text.Encoding]::UTF8.GetBytes($json)
    $headers = @{ apikey = $ch.key; Authorization = ('Bearer ' + $ch.key) }
    try {
        return Invoke-RestMethod -Uri $uri -Method POST -Headers $headers `
            -ContentType 'application/json; charset=utf-8' -Body $bytes -TimeoutSec 40
    } catch {
        $detail = $_.Exception.Message
        try {
            $resp = $_.Exception.Response
            if ($resp) {
                $stream = $resp.GetResponseStream()
                if ($stream) {
                    $reader = New-Object IO.StreamReader($stream)
                    $text = $reader.ReadToEnd()
                    if ($text) {
                        try {
                            $parsed = $text | ConvertFrom-Json
                            if ($parsed.message) { $detail = [string]$parsed.message }
                            elseif ($parsed.hint) { $detail = [string]$parsed.hint }
                        } catch { $detail = $text }
                    }
                }
            }
        } catch { }
        throw ($Fn + ': ' + $detail)
    }
}

function Get-Token {
    if ($script:Token) { return $script:Token }
    $t = (Read-Text $script:TokenFile).Trim()
    if ($t) { $script:Token = $t }
    return $script:Token
}

function Save-Token {
    param([string]$Value)
    $script:Token = $Value
    Write-Text -Path $script:TokenFile -Text $Value -Hidden
}

function New-Hex {
    param([int]$Bytes = 32)
    $buf = New-Object byte[] $Bytes
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($buf) } finally { $rng.Dispose() }
    return (-join ($buf | ForEach-Object { $_.ToString('x2') }))
}

function Send-Enroll {
    return (Register-Computer)
}

function Send-Hello {
    param([switch]$NoThrow)
    $token = Get-Token
    if (-not $token) { throw 'нет токена канала: запусти setup' }
    $ok = Invoke-Rpc -Fn 'relay_hello' -Body @{
        p_token   = $token
        p_host    = $script:HostId
        p_os      = 'Windows'
        p_version = $script:RelayVersion
        p_meta    = Get-ComputerMeta
    }
    if (-not $ok) {
        if ($NoThrow) { return $false }
        throw 'токен не принят сервером'
    }
    return $true
}

function Send-Bye {
    $token = Get-Token
    if (-not $token) { return }
    try { Invoke-Rpc -Fn 'relay_bye' -Body @{ p_token = $token; p_host = $script:HostId } | Out-Null } catch { }
}

function Get-QueuedTasks {
    $token = Get-Token
    $rows = Invoke-Rpc -Fn 'relay_claim' -Body @{ p_token = $token; p_host = $script:HostId }
    if ($null -eq $rows) { return @() }
    return @($rows)
}

function Send-Report {
    param([string]$TaskId, [string]$Status, $Result, [string]$ErrorText, [switch]$Quiet)
    if (@('ok', 'error', 'rejected', 'timeout') -notcontains $Status) { $Status = 'error' }
    $token = Get-Token
    $compact = ConvertTo-CompactTaskResult $Result
    for ($i = 0; $i -lt 3; $i++) {
        try {
            $ok = Invoke-Rpc -Fn 'relay_report' -Body @{
                p_token  = $token
                p_host   = $script:HostId
                p_task   = $TaskId
                p_status = $Status
                p_result = $compact
                p_error  = $ErrorText
            }
            return $ok
        } catch {
            $message = $_.Exception.Message
            # Канал старее моста: relay_report там ещё не знает статус timeout —
            # либо функция отвергает его ('bad status'), либо строка падает на
            # check-констрейнте (новый статус есть в функции, но не в таблице;
            # живой случай 2026-12-17: именно так задача и осталась в claimed).
            if ($Status -eq 'timeout' -and $message -match 'bad status|check constraint|status_check') {
                # Отчёт важнее словаря — уходит error с явной пометкой, иначе
                # задача осталась бы в claimed и её выполнили бы повторно.
                if (-not $Quiet) { Log ('report: канал не знает статус timeout, отправляю error') 'warn' }
                $Status = 'error'
                $ErrorText = ('[timeout] ' + [string]$ErrorText)
                continue
            }
            if (-not $Quiet) { Log ('report: ' + $message) 'warn' }
            Start-Sleep -Seconds (2 * ($i + 1))
        }
    }
    return $false
}

function Add-PendingReport {
    <# Отчёт, который не ушёл, терять нельзя: задача останется в claimed, а аренду
       продлевает heartbeat — сама она в очередь уже не вернётся. #>
    param([string]$TaskId, [string]$Status, $Result, [string]$ErrorText)
    if (-not $script:PendingReports) { Load-PendingReports }
    $rest = @($script:PendingReports | Where-Object { $_.task -ne $TaskId })
    $compact = ConvertTo-CompactTaskResult $Result
    $script:PendingReports = $rest + @(@{ task = $TaskId; status = $Status; result = $compact; error = $ErrorText; tries = 0 })
    Save-PendingReports
}

function Send-PendingReports {
    <# Повтор — на круге heartbeat: Send-Report сам делает попытки с паузой, и на
       каждом опросе очереди он мешал бы забирать задачи. #>
    # @($null) — это массив из одного $null, а не пустой: без этой проверки цикл
    # получал $item = $null и падал на $item.tries, а ошибка уходила в catch hello
    # и выглядела как «канал недоступен» на каждом круге.
    if (-not $script:PendingReports) { Load-PendingReports }
    if (-not $script:PendingReports -or @($script:PendingReports).Count -eq 0) { return }
    $items = @($script:PendingReports)
    $left = @()
    foreach ($item in $items) {
        if (Send-Report -TaskId $item.task -Status $item.status -Result $item.result -ErrorText $item.error -Quiet) {
            Log ('report retry ok ' + $item.task) 'info'
            Dim ('отчёт ' + ([string]$item.task).Substring(0, 8) + ' ушёл повторно')
            continue
        }
        if ([int]$item.tries -lt 2147483647) { $item.tries = [int]$item.tries + 1 }
        if ($item.tries -eq 1 -or ($item.tries % 10) -eq 0) { Log ('report retry ' + $item.tries + ': ' + $item.task) 'warn' }
        $left += $item
    }
    $script:PendingReports = $left
    Save-PendingReports
}

# ------------------------------------------------------------------ ответ ----
function Reply {
    <# Единый формат ответа шага. Им же пользуются плагины. #>
    param([string]$Status = 'ok', [string]$Output = '', $Extra = $null)
    $r = @{ status = $Status; output = [string]$Output }
    if ($Extra) { foreach ($k in $Extra.Keys) { $r[$k] = $Extra[$k] } }
    return $r
}

function Get-MapEntries {
    <# Пары имя/значение из PSCustomObject (пришёл из JSON) или Hashtable (получился
       после подстановок в декларативном плагине). Это разные типы, и
       .PSObject.Properties на Hashtable отдаёт Keys/Values/Count, а не содержимое —
       на этом легко обжечься молча. #>
    param($Map)
    $out = @()
    if ($null -eq $Map) { return $out }
    if ($Map -is [Collections.IDictionary]) {
        foreach ($k in $Map.Keys) { $out += @{ name = [string]$k; value = $Map[$k] } }
        return $out
    }
    foreach ($p in $Map.PSObject.Properties) { $out += @{ name = $p.Name; value = $p.Value } }
    return $out
}

# --------------------------------------------------------------- процессы ----
function Quote-Arg {
    param([string]$Value)
    if ($null -eq $Value) { return '""' }
    if ($Value -eq '') { return '""' }
    if ($Value -notmatch '[\s"]') { return $Value }
    return '"' + ($Value -replace '(\\*)"', '$1$1\"') + '"'
}

function Format-Child {
    param($Run)
    $parts = @()
    if ($Run.out) { $parts += $Run.out.TrimEnd() }
    if ($Run.err) { $parts += ('[stderr]' + "`n" + $Run.err.TrimEnd()) }
    if ($Run.readError) { $parts += ('[bridge: ' + $Run.readError + ']') }
    if ($Run.timedout) {
        if ($Run.stopped) { $parts += '[таймаут: дерево процессов остановлено; код возврата неизвестен]' }
        else { $parts += '[таймаут: процесс остановлен]' }
    }
    if ($Run.job -and -not $Run.outputComplete) {
        $parts += '[вывод неполный: потомок держал поток после выхода процесса]'
    }
    if ($Run.code -ne $null -and $Run.code -ne 0) { $parts += ('[код возврата: ' + $Run.code + ']') }
    return ($parts -join "`n")
}

# ------------------------------------------------------------ шаги: оболочка -
function Invoke-PsStep {
    param($Step)
    $code = [string]$Step.code
    if (-not $code.Trim()) { return (Reply 'error' 'ps: в шаге нет поля code') }

    # Произвольный PS-код может вызвать exit, изменить глобальные обработчики,
    # завершить свой процесс или зависнуть. Запускаем каждый шаг в отдельном
    # powershell.exe: его сбой не может завершить сам мост. Временные файлы
    # передаются как UTF-8, чтобы кириллица в коде/переменных не зависела от ACP.
    $configPath = Join-Path $env:TEMP ('relay-ps-' + [guid]::NewGuid().ToString('N') + '.json')
    $timeout = 300
    if ($Step.timeout) {
        try { $timeout = [Math]::Max(1, [int]$Step.timeout) }
        catch { return (Reply 'error' 'ps: timeout должен быть целым числом секунд') }
    }

    $vars = @{}
    foreach ($entry in (Get-MapEntries $Step.vars)) { $vars[[string]$entry.name] = $entry.value }
    $config = @{
        code = $code
        vars = $vars
        home = $script:HomeDir
        root = $script:RepoDir
        version = $script:RelayVersion
        host = $script:HostId
        task = $script:CurrentTaskId
    }

    try {
        Write-Text -Path $configPath -Text ($config | ConvertTo-Json -Depth 30)
        $shell = Join-Path $PSHOME 'powershell.exe'
        if (-not (Test-Path $shell)) { $shell = Join-Path $PSHOME 'pwsh.exe' }
        $scriptPath = Join-Path $PSScriptRoot 'ps-step.ps1'
        $childArgs = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File ' +
                     (Quote-Arg $scriptPath) + ' ' + (Quote-Arg $configPath)
        $run = Invoke-LongChild -Exe $shell -ArgLine $childArgs -WaitSeconds $timeout -Action 'ps' `
            -Detach (Get-StepDetach $Step) -MaxLifetime (Get-StepMaxLifetime $Step)
        $text = Join-StepRun $run $timeout
        if ($run.timedout) { return (Reply 'timeout' $text @{ job = [string]$run.job }) }
        if ($run.readError -or $run.code -ne 0) { return (Reply 'error' $text) }
        return (Reply 'ok' $text)
    } catch {
        return (Reply 'error' ('ps: не удалось запустить изолированный PowerShell (' + $_.Exception.Message + ')'))
    } finally {
        try { if ([IO.File]::Exists($configPath)) { [IO.File]::Delete($configPath) } } catch { }
    }
}

function Invoke-PythonStep {
    param($Step)
    $exe = 'python'
    if ($Step.python) { $exe = [string]$Step.python }
    $argsList = @()
    $tmp = $null
    if ($Step.code) {
        $tmp = Join-Path $env:TEMP ('relay-' + [guid]::NewGuid().ToString('N') + '.py')
        Write-Text -Path $tmp -Text ([string]$Step.code)
        $argsList += @('-u', (Quote-Arg $tmp))
    } elseif ($Step.file) {
        $file = [string]$Step.file
        if (-not [IO.Path]::IsPathRooted($file)) { $file = Join-Path $script:RepoDir $file }
        $argsList += @('-u', (Quote-Arg $file))
    } else {
        return (Reply 'error' 'python: нужен code или file')
    }
    if ($Step.args) {
        foreach ($a in @($Step.args)) { $argsList += (Quote-Arg ([string]$a)) }
    }
    $timeout = 300
    if ($Step.timeout) { $timeout = [int]$Step.timeout }
    $run = $null
    try {
        $run = Invoke-LongChild -Exe $exe -ArgLine ($argsList -join ' ') -WaitSeconds $timeout -Action 'python' `
            -Env @{ PYTHONIOENCODING = 'utf-8' } -Detach (Get-StepDetach $Step) -MaxLifetime (Get-StepMaxLifetime $Step)
    } catch {
        return (Reply 'error' ('python: не удалось запустить (' + $_.Exception.Message + ')'))
    }
    # временный файл удаляем, только если шаг не остался работать в фоне
    if ($tmp -and -not $run.detached) { try { [IO.File]::Delete($tmp) } catch { } }
    $text = Join-StepRun $run $timeout
    if ($run.timedout) { return (Reply 'timeout' $text @{ job = [string]$run.job }) }
    if ($run.readError -or ($run.code -ne $null -and $run.code -ne 0)) { return (Reply 'error' $text) }
    return (Reply 'ok' $text)
}

function Invoke-ExecStep {
    param($Step)
    $file = [string]$Step.file
    if (-not $file) { $file = [string]$Step.path }
    if (-not $file) { return (Reply 'error' 'exec: нужен file') }
    if ($Step.dir) {
        $dir = [string]$Step.dir
        if (-not [IO.Path]::IsPathRooted($dir)) { $dir = Join-Path $script:RepoDir $dir }
        if ([IO.Directory]::Exists($dir)) {
            # file задан именем, dir — каталогом: ищем имя внутри каталога
            $candidate = Get-ChildItem -Path $dir -Filter $file -Recurse -ErrorAction SilentlyContinue |
                         Select-Object -First 1
            if ($candidate) { $file = $candidate.FullName }
            else { $file = Join-Path $dir $file }
        }
    }
    # repo — корень git-репозитория: без него каждый шаг начинался с `-C <путь>`
    # и кавычки приходилось экранировать в JSON руками
    $stepArgs = @($Step.args)
    if ($Step.repo) { $stepArgs = @('-C', [string]$Step.repo) + $stepArgs }
    $argLine = ''
    if ($stepArgs.Count -gt 0) {
        $pieces = @()
        foreach ($a in $stepArgs) { $pieces += (Quote-Arg ([string]$a)) }
        $argLine = ($pieces -join ' ')
    }
    $timeout = 120
    if ($Step.timeout) { $timeout = [int]$Step.timeout }
    $runDir = ''
    if ($Step.workdir) { $runDir = [string]$Step.workdir }
    $extra = $null
    $entries = @(Get-MapEntries $Step.env)
    if ($entries.Count -gt 0) {
        $extra = @{}
        foreach ($entry in $entries) { $extra[$entry.name] = $entry.value }
    }
    try {
        $common = Resolve-ChildEncoding $Step.outputEncoding 'outputEncoding'
        $stdout = Resolve-ChildEncoding $Step.stdoutEncoding 'stdoutEncoding' $common
        $stderr = Resolve-ChildEncoding $Step.stderrEncoding 'stderrEncoding' $common
        $run = Invoke-LongChild -Exe $file -ArgLine $argLine -WaitSeconds $timeout -RunDir $runDir -Env $extra `
            -OutCodePage $stdout.CodePage -ErrCodePage $stderr.CodePage -Action 'exec' `
            -Detach (Get-StepDetach $Step) -MaxLifetime (Get-StepMaxLifetime $Step)
    } catch {
        return (Reply 'error' ('exec: не удалось запустить (' + $_.Exception.Message + ')'))
    }
    $text = Join-StepRun $run $timeout
    if (-not $text) { $text = '(нет вывода)' }
    if ($run.timedout) { return (Reply 'timeout' $text @{ job = [string]$run.job }) }
    if ($run.readError) { return (Reply 'error' $text) }
    if ($run.code -ne $null -and $run.code -ne 0) { return (Reply 'error' $text) }
    return (Reply 'ok' $text)
}

function Invoke-DownloadStep {
    param($Step)
    return (Invoke-RelayDownload -Step $Step)
}

function Resolve-TargetPath {
    param($Step)
    $target = [string]$Step.path
    if ($target) {
        if (-not [IO.Path]::IsPathRooted($target)) { $target = Join-Path $script:RepoDir $target }
        return $target
    }
    if ($Step.project -and $Step.name) {
        $plugin = Get-PluginById ([string]$Step.project)
        if ($plugin) { return (Join-Path (Get-PluginDir $plugin) ([string]$Step.name)) }
    }
    if ($Step.name) { return (Join-Path $script:RepoDir ([string]$Step.name)) }
    return ''
}

function Invoke-FileStep {
    <# Записать файл на ПК. Источник: текст шага (content) либо канал (name). #>
    param($Step)
    $target = Resolve-TargetPath $Step
    if (-not $target) { return (Reply 'error' 'file: нужен path или name') }

    if ($null -ne $Step.content) {
        $text = [string]$Step.content
        if ([string]$Step.encoding -eq '1251') {
            Write-Bytes -Path $target -Bytes ([Text.Encoding]::GetEncoding(1251).GetBytes($text))
        } elseif ([string]$Step.encoding -match '^(utf8)?bom$') {
            # 5.1 читает UTF-8 без BOM в системной кодовой странице, и доставленный
            # .ps1 с кириллицей не разбирается вовсе. BOM — единственный признак UTF-8.
            Write-Text -Path $target -Text $text -Bom
        } else {
            Write-Text -Path $target -Text $text
        }
        return (Reply 'ok' ('записано: ' + $target))
    }

    $name = [string]$Step.name
    if (-not $name) { $name = [string]$Step.from }
    if (-not $name) { return (Reply 'error' 'file: нужен content или name') }
    $blob = Invoke-Rpc -Fn 'relay_blob_get' -Body @{
        p_token = (Get-Token); p_host = $script:HostId; p_name = $name
    }
    if (-not $blob.ok) { return (Reply 'error' ('file: ' + $name + ' - ' + $blob.reason)) }
    $bytes = [Convert]::FromBase64String([string]$blob.body)
    Write-Bytes -Path $target -Bytes $bytes
    return (Reply 'ok' ('записано: ' + $target + ' (' + $bytes.Length + ' байт из канала)'))
}

function Invoke-PullStep {
    <# Отдать файл с ПК в канал. #>
    param($Step)
    $path = [string]$Step.path
    if (-not $path) { $path = Resolve-TargetPath $Step }
    if (-not $path -or -not [IO.File]::Exists($path)) { return (Reply 'error' ('pull: нет файла ' + $path)) }
    $info = New-Object IO.FileInfo($path)
    if ($info.Length -gt 6291456) { return (Reply 'error' 'pull: файл больше 6 МБ') }
    $bytes = [IO.File]::ReadAllBytes($path)
    $name = [string]$Step.as
    if (-not $name) { $name = $info.Name }
    $taskId = [string]$Step.task
    if (-not $taskId) { $taskId = [string]$script:CurrentTaskId }
    $taskRef = $null
    if ($taskId) { $taskRef = $taskId }
    $ok = Invoke-Rpc -Fn 'relay_upload_put' -Body @{
        p_token = (Get-Token)
        p_host  = $script:HostId
        p_task  = $taskRef
        p_name  = $name
        p_body  = [Convert]::ToBase64String($bytes)
    }
    if (-not $ok) { return (Reply 'error' 'pull: сервер не принял файл') }
    return (Reply 'ok' ('отдано: ' + $name + ' (' + $bytes.Length + ' байт)'))
}

# ------------------------------------------------------------------ плагины --
function Get-PluginDirs {
    $dirs = @()
    foreach ($base in @((Join-Path $script:RepoDir 'plugins'), (Join-Path $script:HomeDir 'plugins'))) {
        if (-not [IO.Directory]::Exists($base)) { continue }
        foreach ($d in @(Get-ChildItem -Path $base -Directory -ErrorAction SilentlyContinue)) {
            $dirs += [string]$d.FullName
        }
    }
    return $dirs
}

function Import-Plugins {
    <# Плагин — каталог с plugin.json (декларативный: имя действия -> шаг) либо
       project.ps1 (скриптовый: Get-RelayManifest + Invoke-RelayStep).
       Ядро про содержимое не знает: плагин сам объявляет свои действия. #>
    $script:Plugins = @()
    $cfg = Read-Json $script:ConfigFile
    $known = @()
    if ($cfg -and $cfg.plugins) { $known = @($cfg.plugins) }

    foreach ($dir in @(Get-PluginDirs)) {
        $id = Split-Path $dir -Leaf
        if ($known.Count -gt 0 -and $known -notcontains '*' -and $known -notcontains $id) { continue }
        $settings = @{}
        if ($cfg -and $cfg.plugin_settings) {
            foreach ($entry in (Get-MapEntries $cfg.plugin_settings.$id)) {
                $settings[$entry.name] = $entry.value
            }
        }
        try {
            $jsonPath = Join-Path $dir 'plugin.json'
            $psPath = Join-Path $dir 'project.ps1'
            if ([IO.File]::Exists($jsonPath)) {
                $doc = Read-Json $jsonPath
                if (-not $doc) { throw 'plugin.json не читается' }
                if ([int]$doc.api -ne 1) { throw ('api ' + $doc.api + ' не поддерживается (нужен 1)') }
                $actions = @()
                if ($doc.actions) { $actions = @($doc.actions.PSObject.Properties.Name) }
                if ($actions.Count -eq 0) { throw 'в plugin.json нет ни одного действия' }
                $script:Plugins += @{
                    id = $id; dir = $dir; name = [string]$doc.name
                    actions = $actions
                    spec = $doc.actions
                    settings = $settings
                    module = $null
                }
            } elseif ([IO.File]::Exists($psPath)) {
                $moduleName = 'relay-plugin-' + $id
                $existing = Get-Module -Name $moduleName -ErrorAction SilentlyContinue
                if ($existing) { Remove-Module $existing -Force -ErrorAction SilentlyContinue }
                # API плагин получает как свои собственные функции, внутри модуля и
                # до загрузки своего файла. Тела функций моста передаются объектами,
                # а не именами: если звать по имени, одноимённая функция в области
                # плагина зовёт сама себя и мост падает с call depth overflow.
                # Import-Module здесь не нужен и вреден — он вынес бы прокси в
                # область моста и затёр бы ими его же функции. Модуль нужен только
                # как адресуемая область для & $module.
                $module = New-Module -Name $moduleName -ArgumentList @($psPath, $script:RelayApi) -ScriptBlock {
                    param($Path, $BridgeApi)
                    Set-Item -Path 'function:Reply' -Value { param($Status = 'ok', $Output = '', $Extra = $null) & ($BridgeApi['Reply']) $Status $Output $Extra }
                    Set-Item -Path 'function:Get-PluginDir' -Value { param($Plugin) & ($BridgeApi['Get-PluginDir']) $Plugin }
                    Set-Item -Path 'function:Get-Settings' -Value { & ($BridgeApi['Get-Settings']) }
                    Set-Item -Path 'function:Write-Log' -Value { param($Message) & ($BridgeApi['Write-Log']) $Message }
                    Set-Item -Path 'function:Get-Blob' -Value { param($Name) & ($BridgeApi['Get-Blob']) $Name }
                    Set-Item -Path 'function:Put-Blob' -Value { param($Name, $Body) & ($BridgeApi['Put-Blob']) $Name $Body }
                    . $Path
                }

                $script:PluginContext = @{ id = $id; dir = $dir; settings = $settings }
                $hasInit = & $module { param($n) [bool](Get-Command $n -ErrorAction SilentlyContinue) } 'Initialize-RelayPlugin'
                if ($hasInit) { & $module { param($s) Initialize-RelayPlugin $s } $settings }
                $manifest = & $module { Get-RelayManifest }
                if (-not $manifest) { throw 'Get-RelayManifest вернул пусто' }
                if ([int]$manifest.api -ne 1) { throw ('api ' + $manifest.api + ' не поддерживается (нужен 1)') }
                $script:Plugins += @{
                    id = $id; dir = $dir; name = [string]$manifest.name
                    actions = @($manifest.actions)
                    spec = $null
                    settings = $settings
                    module = $module
                }
            } else {
                continue
            }
            Log ('plugin loaded: ' + $id) 'info'
        } catch {
            Warn ('плагин ' + $id + ' не загрузился: ' + $_.Exception.Message)
            Log ('plugin failed: ' + $id + ': ' + $_.Exception.Message) 'warn'
        }
    }
    return $script:Plugins
}

function Get-PluginById {
    param([string]$Id)
    foreach ($p in @($script:Plugins)) { if ($p.id -eq $Id) { return $p } }
    return $null
}

function Get-PluginDir {
    param($Plugin)
    if ($Plugin -and $Plugin.dir) { return [string]$Plugin.dir }
    if ($script:PluginContext) { return [string]$script:PluginContext.dir }
    return $script:RepoDir
}

function Get-PluginSettings {
    if ($script:PluginContext) { return $script:PluginContext.settings }
    return @{}
}

function Write-PluginLog {
    param([string]$Message)
    $id = 'plugin'
    if ($script:PluginContext -and $script:PluginContext.id) { $id = [string]$script:PluginContext.id }
    Log ($id + ': ' + $Message) 'plugin'
}

function Get-BlobText {
    param([string]$Name)
    try {
        $blob = Invoke-Rpc -Fn 'relay_blob_get' -Body @{
            p_token = (Get-Token); p_host = $script:HostId; p_name = $Name
        }
        if ($blob.ok) { return [string]$blob.body }
    } catch { Log ('Get-Blob: ' + $_.Exception.Message) 'warn' }
    return ''
}

function Put-BlobText {
    param([string]$Name, [string]$Body)
    try {
        return (Invoke-Rpc -Fn 'relay_upload_put' -Body @{
            p_token = (Get-Token); p_host = $script:HostId; p_task = $null
            p_name = $Name; p_body = $Body
        })
    } catch { Log ('Put-Blob: ' + $_.Exception.Message) 'warn' }
    return $false
}

function Expand-Placeholders {
    <# {dir} и {имя_поля_шага} -> значения. Только для декларативных плагинов. #>
    param($Value, $Step, [string]$Dir)
    if ($null -eq $Value) { return $null }
    if ($Value -is [string]) {
        $text = $Value.Replace('{dir}', $Dir)
        foreach ($entry in (Get-MapEntries $Step)) {
            $text = $text.Replace(('{' + $entry.name + '}'), [string]$entry.value)
        }
        return $text
    }
    if ($Value -is [Collections.IDictionary]) {
        $map = @{}
        foreach ($entry in (Get-MapEntries $Value)) {
            $map[$entry.name] = (Expand-Placeholders $entry.value $Step $Dir)
        }
        return $map
    }
    if ($Value -is [array]) {
        $out = @()
        foreach ($item in $Value) { $out += (Expand-Placeholders $item $Step $Dir) }
        return $out
    }
    if ($Value -is [Management.Automation.PSCustomObject]) {
        $map = @{}
        foreach ($p in $Value.PSObject.Properties) { $map[$p.Name] = (Expand-Placeholders $p.Value $Step $Dir) }
        return $map
    }
    return $Value
}

function Invoke-PluginStep {
    param($Plugin, $Step)
    if ($Plugin.spec) {
        $spec = $Plugin.spec.($Step.action)
        if (-not $spec) { return (Reply 'error' ('плагин ' + $Plugin.id + ': нет действия ' + $Step.action)) }
        $inner = Expand-Placeholders $spec $Step $Plugin.dir
        $inner['internal'] = $true
        return (Invoke-Step $inner)
    }
    $script:PluginContext = @{ id = $Plugin.id; dir = $Plugin.dir; settings = $Plugin.settings }
    return (& $Plugin.module { param($s) Invoke-RelayStep $s } $Step)
}

# -------------------------------------------------------------- шаги: выбор --
function Invoke-Step {
    param($Step)
    $action = [string]$Step.action
    if (-not $action) { return (Reply 'error' 'у шага нет action') }

    # сначала плагин: он знает свои действия, мост про них не знает.
    # internal защищает от рекурсии, когда декларативный плагин разворачивается
    # в базовый шаг с тем же именем.
    if (-not $Step.internal) {
        foreach ($plugin in @($script:Plugins)) {
            if (@($plugin.actions) -contains $action) {
                try { return (Invoke-PluginStep -Plugin $plugin -Step $Step) }
                catch { return (Reply 'error' ('плагин ' + $plugin.id + ': ' + $_.Exception.Message)) }
            }
        }
    }

    switch ($action) {
        'ps'       { return (Invoke-PsStep $Step) }
        'python'   { return (Invoke-PythonStep $Step) }
        'exec'     { return (Invoke-ExecStep $Step) }
        'download' { return (Invoke-DownloadStep $Step) }
        'file'     { return (Invoke-FileStep $Step) }
        'pull'     { return (Invoke-PullStep $Step) }
        'update'   { return (Invoke-UpdateStep $Step) }
        'job'      { return (Invoke-JobStep $Step) }
        default {
            return (Reply 'error' ("неизвестное действие '" + $action + "': его не выполняет ни один плагин"))
        }
    }
}

function Get-RelayJobTreePids {
    <# PID деревьев работающих заданий. Уборка после задачи не должна убивать
       процесс, которым управляют отдельно: иначе 'job status' покажет живое
       задание, а процесса уже нет. #>
    $roots = @()
    foreach ($id in @(Get-RelayJobIds)) {
        $info = Get-RelayJobInfo $id
        if (-not $info) { continue }
        if ($info.state -ne 'running') { continue }
        if ($info.pid -gt 0) { $roots += [int]$info.pid }
    }
    if ($roots.Count -eq 0) { return @() }
    $protected = @{}
    foreach ($root in $roots) { $protected[$root] = $true }
    try {
        $procs = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue)
        for ($round = 0; $round -lt 8; $round++) {
            $added = 0
            foreach ($proc in $procs) {
                $childPid = [int]$proc.ProcessId
                if ($protected.ContainsKey($childPid)) { continue }
                if ($protected.ContainsKey([int]$proc.ParentProcessId)) {
                    $protected[$childPid] = $true
                    $added++
                }
            }
            if ($added -eq 0) { break }
        }
    } catch { }
    return @($protected.Keys)
}

function Stop-TaskChildren {
    <# Погасить процессы, оставшиеся от шагов: иначе шаг с bat/exe (play.bat)
       держит задачу в claimed, пока ребёнок жив. Предков своего PID не трогаем:
       2026-12-13 `taskkill /IM cmd.exe` из шага теста убил агент.
       Деревья работающих заданий тоже не трогаем — ими управляют через 'job'. #>
    try {
        $anc = @{}; $w = $PID
        while ($w) {
            $anc[[int]$w] = $true
            $pp = Get-CimInstance Win32_Process -Filter ('ProcessId=' + $w) -ErrorAction Stop
            if (-not $pp) { break }
            $w = [int]$pp.ParentProcessId
        }
        $protected = @{}
        foreach ($item in @(Get-RelayJobTreePids)) { $protected[[int]$item] = $true }
        $children = @()
        foreach ($proc in @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue)) {
            if ([int]$proc.ParentProcessId -ne $PID) { continue }
            if ($anc.ContainsKey([int]$proc.ProcessId)) { continue }
            $children += $proc
        }
        $killed = 0
        $kept = 0
        foreach ($proc in $children) {
            if ($protected.ContainsKey([int]$proc.ProcessId)) { $kept++; continue }
            Stop-Process -Id $proc.ProcessId -Force -ErrorAction SilentlyContinue
            $killed++
        }
        return @{ killed = $killed; kept = $kept }
    } catch { return @{ killed = 0; kept = 0 } }
}

function Invoke-Task {
    <# Выполнить задачу целиком. По умолчанию останавливаемся на первой ошибке:
       следующий шаг обычно зависит от предыдущего. Продолжать — если в задаче
       явно сказано continue_on_error. #>
    param($Task, [switch]$Local)

    $script:CurrentTaskId = [string]$Task.id
    $script:RemoteExecution = -not $Local -and [bool]$script:CurrentTaskId
    $result = [ordered]@{
        host       = $script:HostId
        agent      = $script:RelayVersion
        started    = (Get-Date).ToUniversalTime().ToString('o')
        status     = 'ok'
        steps      = @()
    }
    $continueOnError = $false
    if ($Task.continue_on_error) { $continueOnError = [bool]$Task.continue_on_error }
    $jobRefs = @()

    foreach ($step in @($Task.steps)) {
        $name = [string]$step.action
        $script:CurrentStepTitle = [string]$step.title
        $started = Get-Date
        $r = $null
        try { $r = Invoke-Step $step }
        catch { $r = Reply 'error' ('исключение: ' + $_.Exception.Message) }
        # плагин мог вернуть пустоту: сервер принимает только ok/error/rejected,
        # а задача, застрявшая в claimed, хуже честной ошибки
        if ($null -eq $r) { $r = Reply 'error' 'шаг вернул пустой ответ' }
        if (-not $r.status) { $r = Reply 'error' ([string]$r.output) }
        $elapsed = [int]((Get-Date) - $started).TotalMilliseconds

        $text = [string]$r.output
        # Один вывод — два предела. В журнал relay_steps уходит текст до
        # MaxStepOutput (20000, предел БД), а в локальный result.steps[].output
        # остаётся прежний MaxOutput (6000): компактный result.output при этом
        # не растёт (его режет ConvertTo-CompactTaskResult), вызывающая сторона
        # не получает неожиданно больше, чем раньше.
        $logText = Limit-RelayOutput $text (Get-RelayStepOutputLimit)
        $text = Limit-RelayOutput $text (Get-RelayResultOutputLimit)

        $entry = [ordered]@{ action = $name; status = [string]$r.status; output = $text; ms = $elapsed }
        if ($script:CurrentStepTitle) { $entry['title'] = $script:CurrentStepTitle }
        if ($r.job) {
            # id задания в результате: по нему спрашивают состояние, логи и
            # отмену, не разыскивая его в каталоге на ПК
            $entry['job'] = [string]$r.job
            $jobRefs += [ordered]@{ id = [string]$r.job; action = $name; state = (Get-RelayJobStateName ([string]$r.job)) }
        }
        $result.steps += $entry

        if (-not $Local -and $Task.id) {
            $mine = Send-StepLog -TaskId ([string]$Task.id) -Action $name -Status ([string]$r.status) -Output $logText -Ms $elapsed -Title $script:CurrentStepTitle
            # сервер сказал "это уже не твоя задача": аренда истекла и её забрал
            # другой мост или другой агент. Работать дальше нельзя: свой отчёт
            # всё равно не примут, а следующий шаг испортит чужой результат.
            if ($mine -eq $false) {
                $entry.status = 'rejected'
                $entry.output = $text + "`n[мост: задачу перехватил другой мост — остановился]"
                $result.status = 'rejected'
                Err '     задачу перехватил другой мост — остановка'
                break
            }
        }

        $mark = 'ok'
        if ($r.status -eq 'error') { $mark = 'ERROR' }
        elseif ($r.status -eq 'timeout') { $mark = 'TIMEOUT (исход неизвестен)' }
        elseif ($r.status -eq 'rejected') { $mark = 'rejected' }
        $label = $name
        if ($script:CurrentStepTitle) { $label += ' [' + $script:CurrentStepTitle + ']' }
        $line = '     ' + $label + ' -> ' + $mark + ' (' + $elapsed + ' ms)'
        if ($r.status -eq 'ok') { Dim $line } else { Err $line }

        if ($r.status -ne 'ok') {
            if ($result.status -eq 'ok') { $result.status = [string]$r.status }
            if (-not $continueOnError) { break }
        }
    }
    if (-not $Local) {
        $cleanup = Stop-TaskChildren
        if ($cleanup.killed -gt 0 -or $cleanup.kept -gt 0) {
            $note = 'погашено: ' + $cleanup.killed
            if ($cleanup.kept -gt 0) { $note += '; оставлено фоновых заданий: ' + $cleanup.kept }
            $result.steps += [ordered]@{ action = 'cleanup'; status = 'ok'; output = $note; ms = 0 }
        }
    }
    if ($jobRefs.Count -gt 0) { $result.jobs = $jobRefs }
    $script:CurrentStepTitle = ''
    $result.finished = (Get-Date).ToUniversalTime().ToString('o')
    return $result
}

function Show-TaskOutput {
    param($TaskResult)
    foreach ($s in @($TaskResult.steps)) {
        if (-not $s.output) { continue }
        Say ('     --- ' + $s.action + ' ---') 'DarkGray'
        foreach ($line in ($s.output -split "`r?`n")) { Say ('     ' + $line) 'Gray' }
    }
}

# ------------------------------------------------------------- старый мост ---
function Get-LegacySpec {
    <# Данные миграции со старого моста: имена задач планировщика и шаблоны
       процессов. В коде ядра их быть не должно, иначе ядро снова начнёт знать
       про конкретную задачу. #>
    $path = Join-Path $PSScriptRoot 'legacy.json'
    $doc = Read-Json $path
    if (-not $doc) { return $null }
    return $doc
}

function Remove-Legacy {
    <# Старый мост ставил сторожевую задачу планировщика, которая поднимала его
       сама. Эту связку надо снять, иначе на ПК окажутся два моста сразу.
       Делается один раз, отметка — migrated.flag. #>
    if ([IO.File]::Exists($script:MigratedFile)) { return }
    $spec = Get-LegacySpec

    if ($spec -and $spec.scheduled_tasks) {
        foreach ($task in @($spec.scheduled_tasks)) {
            try {
                $null = & schtasks /query /tn $task 2>&1
                if ($LASTEXITCODE -eq 0) {
                    & schtasks /delete /tn $task /f 2>&1 | Out-Null
                    Ok ('снята задача планировщика: ' + $task)
                    Log ('removed scheduled task: ' + $task) 'info'
                }
            } catch { }
        }
    }

    if ($spec -and $spec.process_patterns) {
        $pattern = (@($spec.process_patterns) | ForEach-Object { [string]$_ }) -join '|'
        try {
            $procs = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe' OR Name='pwsh.exe'" -ErrorAction Stop |
                       Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -and $_.CommandLine -match $pattern })
            foreach ($p in $procs) {
                try {
                    Stop-Process -Id $p.ProcessId -Force -ErrorAction Stop
                    Ok ('остановлен процесс прошлого моста: ' + $p.ProcessId)
                } catch { }
            }
        } catch { }
    }

    try {
        if (-not (Test-Path $script:HomeDir)) { New-Item -ItemType Directory -Path $script:HomeDir -Force | Out-Null }
        Write-Text -Path $script:MigratedFile -Text ((Get-Date).ToUniversalTime().ToString('o'))
    } catch { }
}

function Get-Session {
    return (Read-Json $script:SessionFile)
}

function Set-Session {
    param([bool]$Open, $Extra = $null)
    $doc = @{
        open     = $Open
        host     = $script:HostId
        pid      = $PID
        version  = $script:RelayVersion
        changed  = (Get-Date).ToUniversalTime().ToString('o')
    }
    if ($Extra) { foreach ($k in $Extra.Keys) { $doc[$k] = $Extra[$k] } }
    try { Write-Json -Path $script:SessionFile -Object $doc } catch { }
}

function Test-SessionAlive {
    $s = Get-Session
    if (-not $s -or -not $s.open -or -not $s.pid) { return $false }
    try { return [bool](Get-Process -Id ([int]$s.pid) -ErrorAction Stop) } catch { return $false }
}

# ----------------------------------------------------------------- режимы ----
function Mode-Setup {
    if (-not $script:Quiet) {
        Say ''
        Say '  relay — setup' 'White'
        Say '  ==============' 'DarkGray'
    }

    if (-not (Test-HomeWritable)) {
        Warn ('каталог ' + $script:HomeDir + ' недоступен на запись, восстанавливаю права')
        if (-not (Repair-HomeAcl)) { return 1 }
    }

    Initialize-ComputerIdentity
    Head '1/4 окружение'
    Ok ('PowerShell ' + $PSVersionTable.PSVersion)
    if (Test-Elevated) {
        Warn 'окно запущено от администратора — мосту это не нужно и может помешать'
        Warn 'лучше закрыть и запустить start.bat обычным двойным щелчком'
    }
    if (Get-Command python -ErrorAction SilentlyContinue) {
        $pyv = ''
        try { $pyv = Out-Text (& python --version 2>&1) } catch { }
        Ok ('python: ' + $pyv)
    } else { Warn 'python не найден — шаги python не будут работать' }
    if (Get-Command git -ErrorAction SilentlyContinue) { Dim 'git есть (нужен плагинам, обновлению — нет)' }
    else { Dim 'git нет — и не нужен: обновление всегда архивом main' }
    Ok ('рабочая копия: ' + $script:RepoDir)

    Remove-Legacy

    Head '2/4 канал'
    Set-ChannelConfig
    $ch = Get-Channel
    Ok ('supabase: ' + $ch.url)
    Ok ('ПК: ' + $script:HostId)

    Head '3/4 регистрация'
    $token = Get-Token
    $ready = $false
    if ($token) {
        try {
            if (Send-Hello -NoThrow) { Ok 'токен принят, ПК узнан'; $ready = $true }
            else { Warn 'сервер не узнал сохранённый токен' }
        } catch { Warn ('сервер не ответил: ' + $_.Exception.Message) }
    } else {
        Dim 'токена ещё нет'
    }
    if (-not $ready) {
        try {
            $null = Send-Enroll
            if (Send-Hello -NoThrow) { Ok 'ПК виден агенту, токен сохранён локально'; $ready = $true }
        } catch {
            Err ('регистрация не прошла: ' + $_.Exception.Message)
            Dim 'проверь интернет; если доступ отозван, его восстанавливает владелец канала'
            return 1
        }
    }
    if (-not $ready) {
        Err 'канал не подтвердил ПК'
        return 1
    }

    Head '4/4 проверка'
    $null = Show-RelaySchema -Probe -Force
    $plugins = Import-Plugins
    if (@($plugins).Count -gt 0) {
        foreach ($p in $plugins) { Ok ('плагин ' + $p.id + ': ' + $p.name + ' -> ' + (@($p.actions) -join ', ')) }
    } else { Dim 'плагинов нет — доступны только базовые шаги' }

    $probe = Invoke-Task -Local -Task ([pscustomobject]@{
        steps = @([pscustomobject]@{ action = 'ps'; code = '"ok " + $PSVersionTable.PSVersion.ToString()' })
    })
    if ($probe.status -ne 'ok') {
        Err 'базовый шаг ps не работает'
        Show-TaskOutput $probe
        return 1
    }
    $first = ''
    if (@($probe.steps).Count -gt 0) { $first = [string]@($probe.steps)[0].output }
    Ok ('шаг ps работает: ' + ($first -replace "`r?`n", ' '))

    $oldCfg = Read-Json $script:ConfigFile
    $cfg = @{}
    if ($oldCfg) {
        foreach ($prop in $oldCfg.PSObject.Properties) { $cfg[$prop.Name] = $prop.Value }
    }
    $cfg['version'] = $script:RelayVersion
    $cfg['host'] = $script:HostId
    $cfg['repo_dir'] = $script:RepoDir
    $cfg['plugins'] = @()
    if (-not $cfg['plugin_settings']) { $cfg['plugin_settings'] = @{} }
    $cfg['poll_seconds'] = $script:PollSecs
    $cfg['configured_at'] = (Get-Date).ToUniversalTime().ToString('o')
    Write-Json -Path $script:ConfigFile -Object $cfg
    Save-Token (Get-Token)
    Set-Session -Open $false
    Log 'setup ok' 'info'

    if (-not $script:Quiet) {
        Head 'готово'
        Ok 'конфиг: ' + $script:ConfigFile
        Dim 'открытое окно моста = канал открыт. Закрыл окно — задачи не идут.'
    }
    return 0
}

function Mode-Run {
    if (Test-SessionAlive) {
        $s = Get-Session
        Warn ('мост уже запущен в окне pid ' + $s.pid)
        Dim 'закрой то окно или выполни stop.bat'
        return 1
    }

    # один экземпляр: два моста на одном ПК начали бы драться за задачи
    $created = $false
    $mutex = New-Object Threading.Mutex($false, $script:MutexName, [ref]$created)
    $got = $false
    try {
        $got = $mutex.WaitOne(0)
    } catch [Threading.AbandonedMutexException] {
        # прошлый мост умер, не освободив мьютекс. Владение при этом получено, и
        # именно этот случай нельзя считать «уже запущен», иначе после падения
        # мост больше не поднимется.
        $got = $true
    }
    if (-not $got) {
        Warn 'мост уже запущен (мьютекс занят)'
        try { $mutex.Dispose() } catch { }
        return 1
    }
    $script:Mutex = $mutex

    $exitCode = 0
    try {
        $ch = Get-Channel
        $null = Import-Plugins
        if (-not (Get-Token)) {
            Err 'нет токена канала — сначала setup (start.bat делает это сам)'
            return 1
        }

        # сначала схема: тогда первый же hello уносит агенту актуальные
        # schema_db и schema_need, а не «неизвестно»
        $schema = Show-RelaySchema -Probe
        if (-not $schema.ok -and $schema.known -and $schema.files) {
            Warn 'агент увидит это расхождение в meta ПК (schema_db < schema_need)'
        }
        Send-Hello | Out-Null
        if ([IO.File]::Exists((Join-Path $script:HomeDir 'host.id'))) {
            $registration = Register-Computer
            if (-not $registration.approved) { Warn 'Новый ПК: агент видит заявку и должен подтвердить её перед первой задачей.' }
        }
        Set-Session -Open $true
        Initialize-RelayJobs
        Load-PendingReports
        try { Send-PendingReports } catch { Log ('pending reports startup: ' + $_.Exception.Message) 'warn' }
        try { $host.UI.RawUI.WindowTitle = 'relay — сессия открыта' } catch { }

        if (-not $script:Quiet) {
            Write-Host ''
            Say ('  relay ' + $script:RelayVersion + ' (схема ' + $script:SchemaNeed + ')') 'White'
            Say ('  ПК:      ' + $script:HostId) 'Gray'
            Say ('  профиль: ' + $script:ProfileName) 'Gray'
            Say ('  канал:   ' + $ch.url) 'Gray'
            $names = @($script:Plugins | ForEach-Object { $_.id })
            $ptext = 'нет'
            if ($names.Count -gt 0) { $ptext = ($names -join ', ') }
            Say ('  плагины: ' + $ptext) 'Gray'
            Say ('  шаги:    ps, python, exec, download, file, pull, update, job') 'Gray'
            Say ('  задания: ' + (Get-RelayJobsDir)) 'Gray'
            Write-Host ''
            Say '  Окно открыто — задачи выполняются. Закрой окно или Ctrl+C, чтобы отключиться.' 'Cyan'
            Say '  ----------------------------------------------------------------' 'DarkGray'
        }
        Log 'session open' 'info'

        # Ctrl+C не должен убивать процесс мгновенно: иначе не уйдёт отчёт и не
        # закроется сессия в session.json. Поэтому перехватываем, ставим флаг и
        # выходим по-хорошему (сервер всё равно страхует: last_seen старше 90 с
        # задач не выдаёт).
        # Обработчик срабатывает в отдельном потоке: никакого вывода и вызовов
        # функций моста отсюда не делаем, только флаг. Если PowerShell всё же
        # откажется вызывать делегат (бывает в неинтерактивных хостах), Ctrl+C
        # остановит конвейер, и блок finally ниже всё равно выполнится.
        $script:CancelKey = [ConsoleCancelEventHandler] {
            param($sender, $eventArgs)
            $eventArgs.Cancel = $true
            $script:Stop = $true
        }
        try { [Console]::add_CancelKeyPress($script:CancelKey) } catch { }

        $lastHello = Get-Date
        $lastBeat = Get-Date
        $helloEvery = 25
        $beatEvery = 60

        while (-not $script:Stop) {
            # завершения фоновых заданий фиксируем без запроса: иначе в meta ПК и
            # в 'job list' задание неделями выглядело бы работающим
            try { Update-RelayJobsWatchdog } catch { Log ('watchdog: ' + $_.Exception.Message) 'warn' }
            $now = Get-Date
            if (($now - $lastHello).TotalSeconds -ge $helloEvery) {
                try {
                    if (-not (Send-Hello -NoThrow)) {
                        Err 'сервер не принял токен'
                        Dim 'нужна повторная регистрация: удали channel.token и запусти start.bat'
                        $exitCode = 1
                        break
                    }
                    $lastHello = Get-Date
                    try { Send-PendingReports } catch { Err ('повтор отчёта: ' + $_.Exception.Message) }
                } catch {
                    Warn ('канал недоступен: ' + $_.Exception.Message)
                    Log ('hello: ' + $_.Exception.Message) 'warn'
                    Start-Sleep -Seconds 5
                    continue
                }
            }

            $tasks = @()
            try { $tasks = @(Get-QueuedTasks) }
            catch {
                $msg = $_.Exception.Message
                if ($msg -match 'unauthorized') {
                    Err 'токен отклонён сервером'
                    $exitCode = 1
                    break
                }
                Warn ('очередь недоступна: ' + $msg)
                Log ('claim: ' + $msg) 'warn'
                Start-Sleep -Seconds 5
                continue
            }

            if ($tasks.Count -eq 0) {
                if (-not $script:Quiet -and ((Get-Date) - $lastBeat).TotalSeconds -ge $beatEvery) {
                    Dim ((Get-Date).ToString('HH:mm:ss') + '  жду задачи')
                    $lastBeat = Get-Date
                }
                Start-Sleep -Seconds $script:PollSecs
                continue
            }

            foreach ($task in $tasks) {
                if ($script:Stop) { break }
                $id = [string]$task.id
                $title = [string]$task.title
                if (-not $title) { $title = [string]$task.kind }
                $short = $id
                if ($short.Length -gt 8) { $short = $short.Substring(0, 8) }
                $count = @($task.steps).Count
                Say ((Get-Date).ToString('HH:mm:ss') + '  -> задача ' + $short + ': ' + $title + ' (' + $count + ' шаг.)') 'White'
                Log ('task ' + $id + ' claimed: ' + $title) 'info'

                $result = Invoke-Task $task
                Show-TaskOutput $result

                $status = [string]$result.status
                $errorText = $null
                if ($status -ne 'ok') {
                    $last = @($result.steps) | Select-Object -Last 1
                    if ($last -and $last.output) {
                        $errorText = [string]$last.output
                        if ($errorText.Length -gt 500) { $errorText = $errorText.Substring(0, 500) }
                    }
                }
                $sent = Send-Report -TaskId $id -Status $status -Result $result -ErrorText $errorText
                if (-not $sent) {
                    # Молча терять нельзя: без отчёта задача навсегда остаётся
                    # claimed, а heartbeat продлевает её аренду.
                    Add-PendingReport -TaskId $id -Status $status -Result $result -ErrorText $errorText
                    Err ('результат задачи ' + $id + ' не ушёл — повторю на следующем круге')
                }
                else {
                    $word = 'готово'
                    if ($status -eq 'error') { $word = 'ошибка' }
                    if ($status -eq 'timeout') { $word = 'исход неизвестен (задание живёт дальше)' }
                    if ($status -eq 'rejected') { $word = 'отклонено' }
                    Say ((Get-Date).ToString('HH:mm:ss') + '  <- ' + $word + ' ' + $short) 'Green'
                }
                Log ('task ' + $id + ' -> ' + $status) 'info'
                $lastBeat = Get-Date
            }
        }
    } catch {
        Err ('мост остановился: ' + $_.Exception.Message)
        Log ('fatal: ' + $_.Exception.Message + ' | ' + $_.ScriptStackTrace) 'error'
        $exitCode = 1
    } finally {
        # дерево процессов не оставляем без надзора: закрытие окна = остановка
        try { Close-RelayJobs } catch { }
        try { Send-Bye } catch { }
        Set-Session -Open $false
        try { $host.UI.RawUI.WindowTitle = 'relay — остановлен' } catch { }
        if ($script:CancelKey) {
            try { [Console]::remove_CancelKeyPress($script:CancelKey) } catch { }
        }
        try { $script:Mutex.ReleaseMutex(); $script:Mutex.Dispose() } catch { }
        Log 'session closed' 'info'
        if (-not $script:Quiet) {
            Write-Host ''
            Say '  мост остановлен. Задачи больше не принимаются.' 'Yellow'
            Dim 'открыть снова: start.bat'
        }
    }
    return $exitCode
}

function Mode-Stop {
    Head 'остановка'
    $killed = 0
    try {
        $targets = Get-RelayStopTargets -ProfileName $script:ProfileName -All:$All
        foreach ($p in $targets) {
            try { Stop-Process -Id $p.ProcessId -Force -ErrorAction Stop; $killed++ } catch { }
        }
    } catch { }
    if ($killed -gt 0) { Ok ('остановлено процессов: ' + $killed) } else { Dim 'работающих окон моста нет' }

    $spec = Get-LegacySpec
    if ($spec -and $spec.scheduled_tasks) {
        foreach ($task in @($spec.scheduled_tasks)) {
            try {
                $null = & schtasks /query /tn $task 2>&1
                if ($LASTEXITCODE -eq 0) {
                    & schtasks /delete /tn $task /f 2>&1 | Out-Null
                    Ok ('снята задача планировщика: ' + $task)
                }
            } catch { }
        }
    }

    $scope = Close-RelayProfileSession -All:$All
    Ok ('сессия закрыта (' + $scope + '): сервер больше не выдаёт этому ПК задачи')
    return 0
}

function Mode-Status {
    if ($All) { return (Show-AllRelayProfiles) }
    Say ''
    Say ('  relay ' + $script:RelayVersion + ' — состояние') 'White'
    Say '  ----------------------' 'DarkGray'

    Say ('  профиль:    ' + $script:ProfileName) 'Gray'
    Say ('  ПК:         ' + $script:HostId) 'Gray'
    Say ('  рабочая копия: ' + $script:RepoDir) 'Gray'
    Say ('  каталог:    ' + $script:HomeDir) 'Gray'
    if ([IO.File]::Exists($script:ConfigFile)) { Ok 'конфиг на месте' } else { Warn 'конфиг не создан (setup не проходил)' }

    $token = (Read-Text $script:TokenFile).Trim()
    if ($token.Length -ge 8) { Ok ('токен канала есть (' + $token.Substring(0, 6) + '…)') }
    elseif ($token) { Warn 'файл токена битый (короткий) — пройди setup заново' }
    else { Warn 'токена нет' }

    try {
        $ch = Get-Channel
        Ok ('канал: ' + $ch.url)
    } catch { Err ('канал не настроен: ' + $_.Exception.Message) }

    $schema = Get-RelaySchemaState
    $schemaText = Format-RelaySchemaState $schema
    if ($schema.ok) { Ok $schemaText } elseif ($schema.known) { Warn $schemaText } else { Dim $schemaText }
    if (-not $schema.ok -and $schema.files) { Dim ('  применить: ' + $schema.files) }

    if (Test-SessionAlive) {
        $s = Get-Session
        Ok ('сессия открыта, pid ' + $s.pid)
    } else { Warn 'сессия закрыта: задачи не принимаются' }

    $plugins = Import-Plugins
    if (@($plugins).Count -gt 0) {
        foreach ($p in $plugins) { Say ('  плагин:     ' + $p.id + ' -> ' + (@($p.actions) -join ', ')) 'Gray' }
    } else { Say '  плагины:    нет' 'Gray' }

    $jobIds = @(Get-RelayJobIds)
    if ($jobIds.Count -gt 0) {
        $shown = 0
        foreach ($jobId in $jobIds) {
            $info = Get-RelayJobInfo $jobId
            if (-not $info) { continue }
            if ($info.state -ne 'running' -and $shown -ge 5) { continue }
            $mark = ' '
            if ($info.state -eq 'running') { $mark = '*' }
            Say (' ' + $mark + ' задание:   ' + $info.id + ' — ' + $info.state + ': ' + $info.command) 'Gray'
            $shown++
        }
        Dim ('  каталог заданий и логи: ' + (Get-RelayJobsDir))
    } else { Say '  задания:    нет' 'Gray' }

    if ([IO.File]::Exists($script:LogFile)) {
        Say '' ; Say '  последние строки лога:' 'DarkGray'
        foreach ($line in (Get-Content $script:LogFile -Tail 8 -ErrorAction SilentlyContinue)) { Dim ($line) }
    }
    Write-Host ''
    return 0
}

function Mode-SelfTest {
    $bad = 0
    Say ''
    Say '  relay — selftest' 'White'
    Say '  ================' 'DarkGray'

    Head 'окружение'
    Ok ('PowerShell ' + $PSVersionTable.PSVersion)
    if ($PSVersionTable.PSVersion.Major -lt 5) { Err 'нужен PowerShell 5.1 или новее'; $bad++ }
    $self = $PSCommandPath
    if ($self -and [IO.File]::Exists($self)) {
        $bytes = [IO.File]::ReadAllBytes($self)
        $hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
        if ($hasBom) { Ok 'файл моста в UTF-8 с BOM' } else { Warn 'нет BOM — кириллица может ломаться на PowerShell 5.1' }
    }
    Ok ('TLS: ' + [Net.ServicePointManager]::SecurityProtocol)

    Head 'канал'
    try {
        $ch = Get-Channel
        Ok ('url: ' + $ch.url)
        if ($ch.enroll_code) { Ok 'код регистрации в конфиге есть' } else { Dim 'кода регистрации нет (ПК уже зарегистрирован)' }
    } catch { Err ('конфиг канала: ' + $_.Exception.Message); $bad++ }

    $token = (Read-Text $script:TokenFile).Trim()
    if ($token) {
        try {
            if (Send-Hello -NoThrow) { Ok 'сервер узнал ПК (hello ok)' }
            else { Err 'сервер не принял токен'; $bad++ }
        } catch { Err ('сеть: ' + $_.Exception.Message); $bad++ }
    } else { Warn 'токена нет — пройди setup' }

    Head 'шаги'
    $probe = Invoke-Task -Local -Task ([pscustomobject]@{
        steps = @(
            [pscustomobject]@{ action = 'ps'; code = '"ps ok "' }
            [pscustomobject]@{ action = 'exec'; file = 'cmd.exe'; args = @('/c', 'echo exec ok') }
        )
    })
    if ($probe.status -eq 'ok') { Ok 'ps и exec работают' } else { Err 'базовые шаги падают'; $bad++ }
    Show-TaskOutput $probe

    Head 'плагины'
    $plugins = Import-Plugins
    if (@($plugins).Count -gt 0) {
        foreach ($p in $plugins) { Ok ($p.id + ' (' + (@($p.actions).Count) + ' действий)') }
    } else { Dim 'плагинов нет' }

    Write-Host ''
    if ($bad -eq 0) { Ok 'всё в порядке' } else { Err ('проблем: ' + $bad) }
    return $bad
}

function Mode-Plugins {
    Say ''
    Say '  плагины' 'White'
    Say '  -------' 'DarkGray'
    Dim ('каталоги: ' + (Join-Path $script:RepoDir 'plugins') + ' и ' + (Join-Path $script:HomeDir 'plugins'))
    $plugins = Import-Plugins
    if (@($plugins).Count -eq 0) {
        Warn 'ни одного плагина не загружено'
        return 0
    }
    foreach ($p in $plugins) {
        Say ''
        Ok ($p.id + ' — ' + $p.name)
        Dim ('путь:   ' + $p.dir)
        foreach ($a in @($p.actions)) { Dim ('шаг:    ' + $a) }
    }
    Write-Host ''
    return 0
}

function Mode-Update {
    Head 'обновление'
    return (Show-RelayUpdate -Force:$Force)
}

function Mode-Auto {
    # Проверка на старте: короткая, молчаливая, никогда не мешает запуску.
    return (Show-RelayAuto)
}

function Mode-Restore {
    Head 'откат ядра'
    return (Show-RelayRestore)
}

function Mode-Task {
    <# Прогон локального JSON без канала: удобно проверить шаги руками. #>
    if (-not $TaskFile) { Err 'укажи -TaskFile путь.json'; return 1 }
    if (-not [IO.Path]::IsPathRooted($TaskFile)) { $TaskFile = Join-Path (Get-Location).Path $TaskFile }
    if (-not [IO.File]::Exists($TaskFile)) { Err ('нет файла ' + $TaskFile); return 1 }
    $doc = $null
    try { $doc = Read-Json $TaskFile } catch { Err ('не удалось прочитать файл: ' + $_.Exception.Message); return 1 }
    if (-not $doc) {
        try { $doc = (Read-Text $TaskFile) | ConvertFrom-Json } catch { Err ('файл не читается как JSON: ' + $_.Exception.Message); return 1 }
    }
    if (-not $doc) { Err ('в файле нет задачи: ' + $TaskFile); return 1 }
    $null = Import-Plugins
    Initialize-RelayJobs
    Say ''
    Say ('  локальный прогон: ' + $TaskFile) 'White'
    $result = Invoke-Task -Local -Task $doc
    Show-TaskOutput $result
    Write-Host ''
    Close-RelayJobs
    if ($result.status -eq 'ok') { Ok 'все шаги прошли' ; return 0 }
    Err ('итог: ' + $result.status)
    return 1
}

# Тела функций моста, которые видят плагины. Снимок делается до первой загрузки
# плагина: внутри плагина эти имена заняты прокси, и звать их по имени нельзя.
$script:RelayApi = @{
    'Reply'         = ${function:Reply}
    'Get-PluginDir' = ${function:Get-PluginDir}
    'Get-Settings'  = ${function:Get-PluginSettings}
    'Write-Log'     = ${function:Write-PluginLog}
    'Get-Blob'      = ${function:Get-BlobText}
    'Put-Blob'      = ${function:Put-BlobText}
}

# ------------------------------------------------------------------- main ----
try {
    if ($Mode -ne 'setup') { Initialize-ComputerIdentity }
    switch ($Mode) {
        'setup'    { exit (Mode-Setup) }
        'run'      { exit (Mode-Run) }
        'stop'     { exit (Mode-Stop) }
        'status'   { exit (Mode-Status) }
        'selftest' { exit (Mode-SelfTest) }
        'update'   { exit (Mode-Update) }
        'auto'     { exit (Mode-Auto) }
        'restore'  { exit (Mode-Restore) }
        'plugins'  { exit (Mode-Plugins) }
        'profile-add' { exit (Invoke-RelayProfileAdd) }
        'task'     { exit (Mode-Task) }
    }
} catch {
    $message = $_.Exception.Message
    Log ('НЕОЖИДАННАЯ ОШИБКА: ' + $message) 'error'
    Log ([string]$_.ScriptStackTrace) 'error'
    Write-Host ''
    Err $message
    if ($_.ScriptStackTrace) {
        foreach ($line in @($_.ScriptStackTrace -split "`r?`n" | Select-Object -First 4)) { Dim ('  ' + $line) }
    }
    Dim ('лог: ' + $script:LogFile)
    if ($Mode -ne 'run' -and -not $script:Quiet) { try { Read-Host '  Enter — закрыть' | Out-Null } catch { } }
    exit 1
}
