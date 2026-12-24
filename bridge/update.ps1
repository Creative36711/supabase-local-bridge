#Requires -Version 5.1
<#
    Обновление кода моста и сверка схемы БД.

    Живёт отдельным файлом по той же причине, что и jobs.ps1: ядро не растёт, а
    логику сравнения версий, чистки и отката можно проверить без сети.

    Два источника правды:
      bridge/version.json — какую версию кода и какую схему БД требует эта копия;
      db/*.sql            — какую схему знает аккаунт Supabase.

    Распространение одностороннее. На ПК нет ни токена, ни (обычно) .git, поэтому
    код приезжает архивом ветки main и никогда не уезжает обратно. Обновление не
    «копирует поверх», а приводит рабочую копию к состоянию репозитория: файлы,
    которых в репозитории больше нет, удаляются. Иначе на диске годами копились
    бы куски прошлых версий, и никто бы не знал, что из них ещё живо.

    Что не трогается никогда: профиль %USERPROFILE%\relay (конфиг, токен, логи,
    задания), каталоги работы (work, shots, out, local), любые скрытые каталоги
    и файлы вне каталогов кода. Свой скрипт кладите в local\ — его не удалят.
#>

$script:RelayZipUrl = 'https://codeload.github.com/Creative36711/supabase-local-bridge/zip/refs/heads/main'
$script:RelayVerUrl = 'https://raw.githubusercontent.com/Creative36711/supabase-local-bridge/main/bridge/version.json'

# Что считается кодом моста: только эти пути обновляются и чистятся.
# plugins вместе с мостом: иначе плагин, добавленный в репозиторий, не доедет до
# уже установленных копий, а удалённый — останется и продолжит грузиться.
$script:RelayManagedDirs  = @('bridge', 'tools', 'db', 'docs', 'tests', 'config', 'plugins')
$script:RelayManagedRoots = @('README.md', 'AGENTS.md')
# Что остаётся на диске при любом обновлении.
$script:RelayKeepDirs  = @('.git', '.venv', 'node_modules', '.cache', 'work', 'shots', 'out', 'local', 'logs', 'tmp')
$script:RelayKeepPaths = @('tests\tmp')

# Проверка обновления на старте: раз в три часа (после неудачи — раз в полчаса).
$script:UpdateCheckHours   = 3
$script:UpdateRetryMinutes = 30

# --------------------------------------------------------------- версия ------
function Get-RelayLocalInfo {
    <# Версия кода и требуемая схема БД из bridge/version.json. Читается напрямую
       через IO: функция вызывается при загрузке ядра, когда помощники ещё не
       определены. Отсутствие файла — не ошибка, а «версия неизвестна». #>
    param([string]$Root = '')
    if (-not $Root) { $Root = $script:RepoDir }
    $info = @{ version = '0.0.0'; schema = 0; released = ''; ok = $false }
    if (-not $Root) { return $info }
    $file = Join-Path (Join-Path $Root 'bridge') 'version.json'
    try {
        if (-not [IO.File]::Exists($file)) { return $info }
        $doc = ([IO.File]::ReadAllText($file, [Text.Encoding]::UTF8) | ConvertFrom-Json)
        if ($doc.version) { $info.version = [string]$doc.version }
        if ($null -ne $doc.schema) { $info.schema = [int]$doc.schema }
        if ($doc.released) { $info.released = [string]$doc.released }
        $info.ok = $true
    } catch { }
    return $info
}

function ConvertTo-RelayVersion {
    <# Только три числа через точку: '1.2.3-beta' сравнивать нельзя, и делать
       вид, что можно, — хуже, чем честно признать номер непонятным. #>
    param([string]$Text)
    $clean = ([string]$Text).Trim()
    if ($clean -notmatch '^[0-9]+\.[0-9]+\.[0-9]+$') { return $null }
    return [version]$clean
}

function Compare-RelayVersion {
    <# $true, если $Remote новее $Local. Непонятный номер новее не считается:
       иначе опечатка в version.json перезапускала бы обновление по кругу. #>
    param([string]$Remote, [string]$Local)
    $left = ConvertTo-RelayVersion $Remote
    $right = ConvertTo-RelayVersion $Local
    if (-not $left) { return $false }
    if (-not $right) { return $true }
    return ($left -gt $right)
}

function Get-RelayRemoteInfo {
    <# Версия из репозитория. Только маленький JSON, а не архив: проверка на
       старте не должна тянуть мегабайты и не должна ждать долго. #>
    param([int]$TimeoutSec = 8)
    $url = $script:RelayVerUrl + '?t=' + [DateTime]::UtcNow.Ticks
    try {
        $answer = Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec $TimeoutSec
        # BOM от CDN ломает ConvertFrom-Json так же молча, как и битый файл
        $body = ([string]$answer.Content).Trim().TrimStart([char]0xFEFF)
        $doc = ($body | ConvertFrom-Json)
        if (-not $doc.version) { return $null }
        $schema = 0
        if ($null -ne $doc.schema) { $schema = [int]$doc.schema }
        return @{ version = [string]$doc.version; schema = $schema; released = [string]$doc.released }
    } catch { return $null }
}

function Get-RelayUpdateStamp {
    <# Когда последний раз проверяли обновление и чем это кончилось. Без отметки
       каждый запуск ходил бы в сеть, а на плохом канале старт бы заметно
       затягивался. #>
    $file = Join-Path $script:HomeDir 'update.check'
    try {
        if (-not [IO.File]::Exists($file)) { return $null }
        $text = ([IO.File]::ReadAllText($file)).Trim()
        if (-not $text) { return $null }
        $parts = $text -split '\s+'
        $at = [datetime]::Parse($parts[0], [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)
        $ok = $true
        if ($parts.Count -gt 1 -and $parts[1] -eq 'fail') { $ok = $false }
        return @{ at = $at; ok = $ok }
    } catch { return $null }
}

function Set-RelayUpdateStamp {
    param([switch]$Failed)
    $file = Join-Path $script:HomeDir 'update.check'
    $mark = 'ok'
    if ($Failed) { $mark = 'fail' }
    $line = [DateTime]::UtcNow.ToString('o') + ' ' + $mark
    try {
        if (-not [IO.Directory]::Exists($script:HomeDir)) { New-Item -ItemType Directory -Path $script:HomeDir -Force | Out-Null }
        [IO.File]::WriteAllText($file, $line, (New-Object Text.UTF8Encoding($false)))
    } catch { }
}

function Test-RelayCheckDue {
    param([int]$Hours = 0, [int]$RetryMinutes = 0)
    $stamp = Get-RelayUpdateStamp
    if (-not $stamp) { return $true }
    $limit = $Hours
    if (-not $stamp.ok) { $limit = $RetryMinutes / 60.0 }
    return (([DateTime]::UtcNow - $stamp.at).TotalHours -ge $limit)
}

# --------------------------------------------------------------- файлы -------
function Test-RelayManagedPath {
    <# Принадлежит ли файл коду моста. Правило нужно чистке: удаляется только то,
       что лежит в каталогах кода и пропало из репозитория. #>
    param([string]$Relative)
    $rel = ([string]$Relative).Replace('/', '\').Trim('\')
    if (-not $rel) { return $false }
    foreach ($keep in $script:RelayKeepPaths) {
        if ($rel -like ($keep + '\*')) { return $false }
    }
    $parts = $rel -split '\\'
    foreach ($part in $parts) {
        if ($part.StartsWith('.')) { return $false }
    }
    $first = $parts[0].ToLowerInvariant()
    if ($script:RelayKeepDirs -contains $first) { return $false }
    if ($parts.Count -eq 1) {
        if ($script:RelayManagedRoots -contains $parts[0]) { return $true }
        # Батники профилей создаются на ПК через add-profile.bat: обновление
        # не должно их удалять как «исчезнувшие из репозитория».
        if ($parts[0] -match '^start-[A-Za-z0-9][A-Za-z0-9_-]*\.bat$') { return $false }
        return $parts[0].ToLowerInvariant().EndsWith('.bat')
    }
    return ($script:RelayManagedDirs -contains $first)
}

function Get-RelayFileMap {
    <# Карта файлов: путь -> размер и sha256. Хеш считается потоком: репозиторий
       небольшой, но привычка читать файл целиком в память уже один раз стоила
       дорого. #>
    param([string]$Root, [switch]$ManagedOnly)
    $map = @{}
    if (-not $Root -or -not [IO.Directory]::Exists($Root)) { return $map }
    $cut = $Root.TrimEnd('\').Length + 1
    foreach ($file in @(Get-ChildItem -Path $Root -Recurse -File -Force -ErrorAction SilentlyContinue)) {
        if ($file.FullName.Length -le $cut) { continue }
        $rel = $file.FullName.Substring($cut)
        if ($ManagedOnly -and -not (Test-RelayManagedPath $rel)) { continue }
        $hash = ''
        try {
            $sha = [Security.Cryptography.SHA256]::Create()
            $stream = [IO.File]::OpenRead($file.FullName)
            try { $hash = [BitConverter]::ToString($sha.ComputeHash($stream)).Replace('-', '').ToLowerInvariant() }
            finally { $stream.Dispose(); $sha.Dispose() }
        } catch { $hash = '' }
        $map[$rel.ToLowerInvariant()] = @{ rel = $rel; bytes = $file.Length; hash = $hash }
    }
    return $map
}

function Sync-RelayCopy {
    <# Приводит рабочую копию к состоянию распакованного архива: добавляет,
       перезаписывает и удаляет. Без -Apply только считает, что изменится. #>
    param([string]$Source, [string]$Target, [switch]$Apply)
    $result = @{ ok = $false; error = ''; added = @(); changed = @(); removed = @(); files = 0 }
    if (-not $Source -or -not [IO.Directory]::Exists($Source)) {
        $result.error = 'нет каталога архива'
        return $result
    }
    foreach ($need in @('bridge\bridge.ps1', 'bridge\update.ps1', 'bridge\jobs.ps1', 'bridge\version.json')) {
        if (-not [IO.File]::Exists((Join-Path $Source $need))) {
            $result.error = 'в архиве нет ' + $need
            return $result
        }
    }
    $src = Get-RelayFileMap -Root $Source
    $dst = Get-RelayFileMap -Root $Target -ManagedOnly
    foreach ($key in @($src.Keys)) {
        $file = $src[$key]
        if (-not (Test-RelayManagedPath $file.rel)) { continue }
        $result.files = $result.files + 1
        if (-not $dst.ContainsKey($key)) { $result.added += $file.rel; continue }
        if ($dst[$key].hash -ne $file.hash -or $dst[$key].bytes -ne $file.bytes) { $result.changed += $file.rel }
    }
    foreach ($key in @($dst.Keys)) {
        if (-not $src.ContainsKey($key)) { $result.removed += $dst[$key].rel }
    }
    if (-not $Apply) { $result.ok = $true; return $result }

    $errors = @()
    foreach ($key in @($src.Keys)) {
        $file = $src[$key]
        if (-not (Test-RelayManagedPath $file.rel)) { continue }
        $to = Join-Path $Target $file.rel
        try {
            $dir = Split-Path $to -Parent
            if ($dir -and -not [IO.Directory]::Exists($dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
            Copy-Item -Path (Join-Path $Source $file.rel) -Destination $to -Force
        } catch { $errors += ($file.rel + ': ' + $_.Exception.Message) }
    }
    foreach ($rel in @($result.removed)) {
        if (-not (Test-RelayManagedPath $rel)) { continue }
        try { [IO.File]::Delete((Join-Path $Target $rel)) }
        catch { $errors += ($rel + ': ' + $_.Exception.Message) }
    }
    # пустые каталоги после чистки: репозиторий их не хранит, и копия не должна
    foreach ($name in $script:RelayManagedDirs) {
        $dir = Join-Path $Target $name
        if (-not [IO.Directory]::Exists($dir)) { continue }
        $subs = @(Get-ChildItem -Path $dir -Recurse -Directory -Force -ErrorAction SilentlyContinue)
        foreach ($sub in ($subs | Sort-Object { $_.FullName.Length } -Descending)) {
            if (@(Get-ChildItem -Path $sub.FullName -Force -ErrorAction SilentlyContinue).Count -eq 0) {
                try { Remove-Item $sub.FullName -Recurse -Force } catch { }
            }
        }
    }
    if ($errors.Count -gt 0) { $result.error = ($errors -join '; ') }
    $result.ok = ($errors.Count -eq 0)
    return $result
}

function Test-RelayLocalEdits {
    <# Есть ли у рабочей копии правки в файлах, которые заменяет обновление.
       Люди получают код архивом и .git не имеют, но разработчик репозитория —
       имеет, и затирать его работу нельзя. При этом пользовательская папка
       может быть git-копией с чужими файлами (work, local, tests	mp,
       start-<profile>.bat): Sync-RelayCopy их не трогает, и блокировать
       обновление они не должны. Поэтому из вывода git оставляем только
       управляемые пути. Смотрим неиндексированные изменения: обновление
       индексирует то, что записало само (HEAD копии не двигается), иначе
       после первого же обновления копия навсегда выглядела бы грязной. #>
    param([string]$Root = '')
    if (-not $Root) { $Root = $script:RepoDir }
    if (-not $Root -or -not [IO.Directory]::Exists((Join-Path $Root '.git'))) {
        return @{ dirty = $false; note = 'копия без git' }
    }
    if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
        return @{ dirty = $false; note = 'git не найден' }
    }
    $saved = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $changed = & cmd.exe /c ('git -C "' + $Root + '" diff --name-only 2>&1')
        $others = & cmd.exe /c ('git -C "' + $Root + '" ls-files --others --exclude-standard 2>&1')
    } finally { $ErrorActionPreference = $saved }
    $out = @($changed) + @($others) | Where-Object {
        $_ -and ([string]$_).Trim() -and (Test-RelayManagedPath ([string]$_))
    }
    $text = (($out | Out-String)).Trim()
    if ($text) { return @{ dirty = $true; note = $text } }
    return @{ dirty = $false; note = '' }
}

function Index-RelayCopy {
    <# Индексируем записанное. HEAD копии обновление не двигает, и без индексации
       следующая проверка правок приняла бы наши же файлы за правки руками. #>
    param([string]$Root)
    if (-not [IO.Directory]::Exists((Join-Path $Root '.git'))) { return }
    if (-not (Get-Command git -ErrorAction SilentlyContinue)) { return }
    $saved = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $null = & cmd.exe /c ('git -C "' + $Root + '" add -A 2>&1') } finally { $ErrorActionPreference = $saved }
}

function Backup-RelayCore {
    <# Копия ядра перед обновлением: если новая версия сломается не на разборе
       файла, а в работе, start.bat откатит её одной командой. #>
    param([string]$Root = '')
    if (-not $Root) { $Root = $script:RepoDir }
    $store = Join-Path $script:HomeDir 'prev'
    try {
        $src = Join-Path $Root 'bridge'
        if (-not [IO.Directory]::Exists($src)) { return $false }
        $back = Join-Path $store 'bridge'
        if (-not [IO.Directory]::Exists($back)) { New-Item -ItemType Directory -Path $back -Force | Out-Null }
        foreach ($file in @(Get-ChildItem -Path $src -File -Force -ErrorAction SilentlyContinue)) {
            Copy-Item -Path $file.FullName -Destination (Join-Path $back $file.Name) -Force
        }
        return $true
    } catch { return $false }
}

function Restore-RelayCore {
    <# Откат ядра к тому, что работало до последнего обновления. Схему БД не
       трогает: она назад не откатывается, и это отдельное решение человека. #>
    param([string]$Root = '')
    if (-not $Root) { $Root = $script:RepoDir }
    $back = Join-Path (Join-Path $script:HomeDir 'prev') 'bridge'
    if (-not [IO.Directory]::Exists($back)) { return @{ ok = $false; error = 'нет сохранённой копии ядра'; version = '' } }
    try {
        $dst = Join-Path $Root 'bridge'
        if (-not [IO.Directory]::Exists($dst)) { New-Item -ItemType Directory -Path $dst -Force | Out-Null }
        foreach ($file in @(Get-ChildItem -Path $back -File -Force -ErrorAction SilentlyContinue)) {
            Copy-Item -Path $file.FullName -Destination (Join-Path $dst $file.Name) -Force
        }
        $info = Get-RelayLocalInfo -Root $Root
        return @{ ok = $true; error = ''; version = $info.version }
    } catch { return @{ ok = $false; error = $_.Exception.Message; version = '' } }
}

function Update-RelayCode {
    <# Скачать архив main и привести копию к нему. Возвращает отчёт, а не пишет в
       консоль: этим пользуются и шаг update, и старт, и update.bat. #>
    param([string]$Root = '', [switch]$Force)
    if (-not $Root) { $Root = $script:RepoDir }
    $before = Get-RelayLocalInfo -Root $Root
    $report = @{
        updated = $false; skipped = ''; error = ''
        version_before = $before.version; version_after = $before.version
        schema = $before.schema; added = 0; changed = 0; removed = @()
    }
    if (-not $Force) {
        $edits = Test-RelayLocalEdits -Root $Root
        if ($edits.dirty) {
            $report.skipped = 'в рабочей копии есть незакоммиченные правки (git status не пуст)'
            return $report
        }
    }
    $zip = Join-Path $env:TEMP ('relay-src-' + [guid]::NewGuid().ToString('N') + '.zip')
    $tmp = Join-Path $env:TEMP ('relay-src-' + [guid]::NewGuid().ToString('N'))
    try {
        Invoke-WebRequest -Uri $script:RelayZipUrl -OutFile $zip -UseBasicParsing -TimeoutSec 180
        Expand-Archive -Path $zip -DestinationPath $tmp -Force
        $top = @(Get-ChildItem $tmp -Directory)
        if ($top.Count -eq 0) { $report.error = 'архив пуст'; return $report }
        $source = $top[0].FullName
        $null = Backup-RelayCore -Root $Root
        $sync = Sync-RelayCopy -Source $source -Target $Root -Apply
        if (-not $sync.ok) { $report.error = $sync.error; return $report }
        $after = Get-RelayLocalInfo -Root $Root
        $report.version_after = $after.version
        $report.schema = $after.schema
        $report.added = @($sync.added).Count
        $report.changed = @($sync.changed).Count
        $report.removed = @($sync.removed)
        $report.updated = (($report.added + $report.changed + $report.removed.Count) -gt 0)
        Index-RelayCopy -Root $Root
        return $report
    } catch {
        $report.error = $_.Exception.Message
        return $report
    } finally {
        try { if ([IO.File]::Exists($zip)) { [IO.File]::Delete($zip) } } catch { }
        try { if ([IO.Directory]::Exists($tmp)) { Remove-Item $tmp -Recurse -Force } } catch { }
    }
}

# --------------------------------------------------------------- схема -------
function Read-RelaySchemaCached {
    param()
    $file = Join-Path $script:HomeDir 'schema.json'
    try {
        if (-not [IO.File]::Exists($file)) { return $null }
        $doc = ([IO.File]::ReadAllText($file, [Text.Encoding]::UTF8) | ConvertFrom-Json)
        if ($null -eq $doc) { return $null }
        return @{ db = [int]$doc.db; at = [string]$doc.at }
    } catch { return $null }
}

function Save-RelaySchemaCached {
    param([int]$Db = -1)
    $file = Join-Path $script:HomeDir 'schema.json'
    $doc = [pscustomobject]@{ db = $Db; at = [DateTime]::UtcNow.ToString('o') }
    try {
        if (-not [IO.Directory]::Exists($script:HomeDir)) { New-Item -ItemType Directory -Path $script:HomeDir -Force | Out-Null }
        [IO.File]::WriteAllText($file, ($doc | ConvertTo-Json -Compress), (New-Object Text.UTF8Encoding($false)))
    } catch { }
}

function Get-RelaySchemaState {
    <# Что за схема в аккаунте Supabase и чего ждёт этот код.

       Три ответа намеренно не смешиваются: «схема старая», «схема свежая» и
       «спросить не удалось». Второй не должен притворяться первым, а третий —
       ни тем, ни другим: неизвестность так и называется. #>
    param([int]$Need = 0, [switch]$Probe, [switch]$Force)
    if ($Need -le 0) { $Need = [int]$script:SchemaNeed }
    if ($Need -le 0) { $Need = [int](Get-RelayLocalInfo).schema }
    $db = -1
    $known = $false
    $note = ''
    $at = ''
    $cached = Read-RelaySchemaCached
    if ($cached) { $db = $cached.db; $known = $true; $at = $cached.at }
    if ($Probe) {
        $fresh = $false
        if ($cached -and $cached.at) {
            try { $fresh = ((([DateTime]::UtcNow) - [datetime]::Parse($cached.at)).TotalSeconds -lt 600) } catch { $fresh = $false }
        }
        if (-not $fresh -or $Force) {
            $answer = $null
            $failed = ''
            try { $answer = Invoke-Rpc -Fn 'relay_schema_version' -Body @{} }
            catch {
                $failed = $_.Exception.Message
                # PGRST202 — функции нет: схема старше первой версии, это ответ, а не сбой
                if ($failed -match 'PGRST202|Could not find the function|does not exist|schema cache') { $answer = 0 }
            }
            if ($null -ne $answer) {
                $text = ([string]$answer).Trim()
                if ($text -match '^[0-9]+$') {
                    $db = [int]$text
                    $known = $true
                    $note = ''
                    Save-RelaySchemaCached -Db $db
                    $at = [DateTime]::UtcNow.ToString('o')
                } else {
                    $known = $false
                    $note = 'непонятный ответ: ' + $text
                }
            } else {
                $note = $failed
            }
        }
    }
    $files = ''
    if ($known -and $db -lt $Need) {
        if ($db -le 0) { $files = 'db/channel.sql, затем db/multi-pc.sql' }
        else { $files = 'db/multi-pc.sql' }
    }
    $isOk = ($known -and $db -ge $Need)
    return @{ db = $db; need = $Need; known = $known; ok = $isOk; files = $files; note = $note; at = $at }
}

function Format-RelaySchemaState {
    <# Одна строка для человека и для лога. Проверяется в win_smoke без сети. #>
    param($State)
    if ($null -eq $State) { return 'схема БД: неизвестно' }
    if ($State.ok) { return ('схема БД ' + $State.db + ' из ' + $State.need + ' — совпадает') }
    if (-not $State.known) {
        $reason = [string]$State.note
        if (-not $reason) { $reason = 'нет данных' }
        return ('схема БД не проверена: ' + $reason)
    }
    return ('схема БД ' + $State.db + ' из ' + $State.need + ' — применить ' + $State.files)
}

function Show-RelaySchema {
    param([switch]$Probe, [switch]$Force)
    $state = Get-RelaySchemaState -Probe:$Probe -Force:$Force
    $text = Format-RelaySchemaState $state
    if ($state.ok) { Ok $text }
    elseif ($state.known) { Warn $text }
    else { Dim $text }
    if (-not $state.ok -and $state.files) {
        Dim '  файлы в db\ идемпотентны: применять можно повторно, данные не теряются'
    }
    return $state
}

# --------------------------------------------------------------- режимы ------
function Show-RelayUpdate {
    <# update.bat: применить свежий main сейчас, с отчётом. #>
    param([switch]$Force)
    $report = Update-RelayCode -Force:$Force
    if ($report.skipped) {
        Warn ('обновление пропущено: ' + $report.skipped)
        Dim 'если правки не нужны: git checkout -- . и повторить, либо update.bat force'
        return 0
    }
    if ($report.error) {
        Err ('обновление не удалось: ' + $report.error)
        Dim ('код остался прежним: ' + $report.version_before)
        return 1
    }
    if ($report.version_before -ne $report.version_after) {
        Ok ('версия ' + $report.version_before + ' -> ' + $report.version_after)
    } else {
        Dim ('версия ' + $report.version_after + ', файлы сверены с репозиторием')
    }
    Dim ('файлов в репозитории: ' + ($report.added + $report.changed) + ' обновлено, ' + @($report.removed).Count + ' удалено')
    $shown = 0
    foreach ($name in @($report.removed)) {
        if ($shown -ge 5) { Dim ('  ... и ещё ' + (@($report.removed).Count - 5)); break }
        Dim ('  удалён: ' + $name)
        $shown++
    }
    if ($report.schema -gt 0) {
        Dim ('эта версия ждёт схему БД ' + $report.schema + ': db\channel.sql и db\multi-pc.sql')
    }
    Write-Host ''
    Dim 'запусти start.bat, чтобы работать на новой версии'
    return 0
}

function Show-RelayAuto {
    <# Проверка обновления на старте (start.bat -> auto).

       Молчит, если делать нечего. Любая сетевая неудача — это не ошибка запуска,
       а обычный запуск на том коде, который уже лежит на диске: без интернета
       мост обязан подниматься. #>
    param([switch]$Force)
    if ($env:RELAY_UPDATE -eq '0') { return 0 }
    if (-not $Force -and -not (Test-RelayCheckDue -Hours $script:UpdateCheckHours -RetryMinutes $script:UpdateRetryMinutes)) { return 0 }
    $local = Get-RelayLocalInfo
    $remote = Get-RelayRemoteInfo
    if (-not $remote) {
        Set-RelayUpdateStamp -Failed
        Log 'update: проверка не удалась (нет сети или репозиторий недоступен)' 'info'
        return 0
    }
    Set-RelayUpdateStamp
    if (-not (Compare-RelayVersion $remote.version $local.version)) { return 0 }
    Say ('  есть версия ' + $remote.version + ' (здесь ' + $local.version + '), обновляю код') 'Cyan'
    $report = Update-RelayCode
    if ($report.skipped) {
        Warn ('обновление пропущено: ' + $report.skipped)
        return 0
    }
    if ($report.error) {
        Warn ('обновление не удалось: ' + $report.error)
        Dim 'продолжаю на том, что есть'
        return 0
    }
    if ($report.version_after -ne $local.version) {
        Ok ('версия ' + $local.version + ' -> ' + $report.version_after)
    } else {
        Dim 'файлы уже совпадали с репозиторием'
    }
    if ($report.schema -gt 0) {
        Dim ('эта версия ждёт схему БД ' + $report.schema + ': если в аккаунте меньше — db\multi-pc.sql')
    }
    Log ('update: ' + $local.version + ' -> ' + $report.version_after +
         ' (+' + $report.added + ' ~' + $report.changed + ' -' + @($report.removed).Count + ')') 'info'
    return 0
}

function Show-RelayRestore {
    $result = Restore-RelayCore
    if (-not $result.ok) {
        Err ('откат невозможен: ' + $result.error)
        return 1
    }
    Ok ('ядро откатано к версии ' + $result.version)
    Dim 'схема БД не откатывается: данные и функции остаются как были'
    return 0
}

function Invoke-UpdateStep {
    <# Шаг update: агент может обновить ПК, не дожидаясь перезапуска. #>
    param($Step)
    $force = $false
    if ($Step.force) { $force = $true }
    $report = Update-RelayCode -Force:$force
    if ($report.skipped) {
        return (Reply 'ok' ('обновление пропущено: ' + $report.skipped) @{
            updated = $false; skipped = $report.skipped; version = $report.version_before
        })
    }
    if ($report.error) { return (Reply 'error' ('update: ' + $report.error)) }
    $state = Get-RelaySchemaState -Probe -Force
    $text = 'версия ' + $report.version_before + ' -> ' + $report.version_after +
            '; файлов обновлено ' + ($report.added + $report.changed) +
            ', удалено ' + @($report.removed).Count +
            '; ' + (Format-RelaySchemaState $state)
    return (Reply 'ok' $text @{
        updated         = $report.updated
        version_before  = $report.version_before
        version_after   = $report.version_after
        added           = $report.added
        changed         = $report.changed
        removed         = @($report.removed)
        needs_restart   = $report.updated
        schema          = @{ db = $state.db; need = $state.need; ok = $state.ok; files = $state.files }
    })
}
