#Requires -Version 5.1
<#
    profiles.ps1 — изолированные профили на одном ПК (один профиль = один Supabase-проект).

    Код моста общий и лежит в одной папке; состояние каждого подключения живёт
    в своём каталоге: config.json, channel.token, host.id, session.json, логи,
    фоновые задания, отчёты, кэш схемы, отметка проверки обновления.
    Мьютекс и имя сессии тоже пери-профильные, поэтому несколько окон на одном
    ПК не мешают друг другу и не создают очередей друг другу (очереди разные
    на уровне проектов Supabase).

    По умолчанию (профиль default / псевдоним personal) используется старый
    каталог %USERPROFILE%\relay: существующая установка сохраняет токен,
    одобренный hostname и все настройки без переподтверждения.
#>

function Normalize-RelayProfileName {
    param([string]$Name)
    $clean = ([string]$Name).Trim().Trim('"').Trim("'")
    if (-not $clean -or $clean -ieq 'default' -or $clean -ieq 'personal') { return 'default' }
    if ($clean -notmatch '^[A-Za-z0-9][A-Za-z0-9_-]{0,31}$') {
        throw 'имя профиля: только латиница, цифры, _ и -, от 1 до 32 символов'
    }
    return $clean
}

function Set-RelayProfilePaths {
    param([string]$Name, [string]$Directory)
    $script:ProfileName = $Name
    $script:HomeDir = $Directory
    $script:LogDir = Join-Path $Directory 'logs'
    $script:LogFile = Join-Path $script:LogDir 'bridge.log'
    $script:ConfigFile = Join-Path $Directory 'config.json'
    $script:TokenFile = Join-Path $Directory 'channel.token'
    $script:SessionFile = Join-Path $Directory 'session.json'
    $script:MigratedFile = Join-Path $Directory 'migrated.flag'
    if ($Name -eq 'default') { $script:MutexName = 'relay-agent' }
    else { $script:MutexName = 'relay-agent-' + $Name }
    $script:Channel = $null
    $script:Token = ''
    $script:SchemaState = $null
    $script:Plugins = @()
}

function Initialize-RelayProfile {
    <# Вызывается при загрузке bridge.ps1 до чтения config.json. #>
    param([string]$Name = '')
    $profile = Normalize-RelayProfileName $Name
    $root = Join-Path $env:USERPROFILE 'relay'
    $script:ProfilesRoot = Join-Path $root 'profiles'
    $directory = $null
    if ($profile -eq 'default') {
        # Старая установка остаётся на месте: токен и одобренный ПК не теряются.
        foreach ($marker in @('config.json', 'channel.token', 'host.id')) {
            if ([IO.File]::Exists((Join-Path $root $marker))) { $directory = $root; break }
        }
        if (-not $directory) { $directory = Join-Path $script:ProfilesRoot 'default' }
    } else {
        $directory = Join-Path $script:ProfilesRoot $profile
    }
    Set-RelayProfilePaths -Name $profile -Directory $directory
    return $directory
}

function Get-RelayProfileList {
    <# Все каталоги профилей: legacy-корень (если есть) и каждый profiles\<имя>. #>
    $list = New-Object System.Collections.ArrayList
    $legacy = Join-Path $env:USERPROFILE 'relay'
    $hasLegacy = $false
    foreach ($marker in @('config.json', 'channel.token', 'host.id')) {
        if ([IO.File]::Exists((Join-Path $legacy $marker))) { $hasLegacy = $true; break }
    }
    if ($hasLegacy) { [void]$list.Add(@{ name = 'default'; dir = $legacy }) }
    $profilesRoot = Join-Path $legacy 'profiles'
    if ([IO.Directory]::Exists($profilesRoot)) {
        foreach ($dir in (Get-ChildItem $profilesRoot -Directory -ErrorAction SilentlyContinue | Sort-Object Name)) {
            if ($dir.Name -notmatch '^[A-Za-z0-9][A-Za-z0-9_-]{0,31}$') { continue }
            [void]$list.Add(@{ name = $dir.Name; dir = $dir.FullName })
        }
    }
    if ($list.Count -eq 0) { [void]$list.Add(@{ name = 'default'; dir = (Join-Path $profilesRoot 'default') }) }
    return @($list)
}

function Show-AllRelayProfiles {
    <# status.bat -All: один отчёт по каждому профилю, без смешивания состояний. #>
    $All = $false   # Mode-Status иначе снова вызвал бы этот режим (рекурсия)
    $saved = @{ name = $script:ProfileName; home = $script:HomeDir }
    try {
        foreach ($entry in (Get-RelayProfileList)) {
            Set-RelayProfilePaths -Name $entry.name -Directory $entry.dir
            Head ('профиль: ' + $entry.name)
            $null = Mode-Status
        }
    } finally {
        Set-RelayProfilePaths -Name $saved.name -Directory $saved.home
    }
    return 0
}

function Send-AllRelayBye {
    <# stop.bat -All: закрываем сессию во всех профилях, у которых есть токен. #>
    $saved = @{ name = $script:ProfileName; home = $script:HomeDir }
    try {
        foreach ($entry in (Get-RelayProfileList)) {
            Set-RelayProfilePaths -Name $entry.name -Directory $entry.dir
            try { Send-Bye } catch { }
            Set-Session -Open $false
        }
    } finally {
        Set-RelayProfilePaths -Name $saved.name -Directory $saved.home
    }
}

function Get-RelayStopTargets {
    <# Какие окна моста останавливать: только выбранный профиль, все или default. #>
    param([string]$ProfileName = 'default', [switch]$All)
    $procs = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe' OR Name='pwsh.exe'" -ErrorAction Stop |
               Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -and $_.CommandLine -match 'bridge\.ps1' })
    if ($All) { return $procs }
    if ($ProfileName -eq 'default') {
        return @($procs | Where-Object {
            $m = [regex]::Match([string]$_.CommandLine, '(?i)-Profile\s+["'']?([A-Za-z0-9_-]+)["'']?')
            -not $m.Success -or ((Normalize-RelayProfileName $m.Groups[1].Value) -eq 'default')
        })
    }
    $re = '(?i)-Profile\s+["'']?' + [regex]::Escape($ProfileName) + '["'']?(?=\s|$)'
    return @($procs | Where-Object { [string]$_.CommandLine -match $re })
}

function Add-RelayProfileLauncher {
    <# Создаём тонкий батник под проект: не копия репозитория, а вызов start.bat. #>
    param([string]$Name)
    $clean = ([string]$Name).Trim()
    try { $profile = Normalize-RelayProfileName $clean } catch { Err $_.Exception.Message; return 1 }
    if ($profile -eq 'default') {
        Warn 'профиль default уже запускается через start.bat'
        return 1
    }
    $path = Join-Path $script:RepoDir ('start-' + $profile + '.bat')
    if ([IO.File]::Exists($path)) {
        Warn ('файл уже есть: ' + $path)
        return 1
    }
    $lines = @(
        '@echo off',
        ('rem relay - start profile ' + $profile + '. ASCII only.'),
        ('call "%~dp0start.bat" ' + $profile)
    )
    $text = ($lines -join "`r`n") + "`r`n"
    [IO.File]::WriteAllText($path, $text, (New-Object Text.UTF8Encoding($false)))
    Ok ('создан ' + (Split-Path $path -Leaf))
    Dim ('профиль: ' + (Join-Path $script:ProfilesRoot $profile))
    Dim ('в новом проекте Supabase примени db\channel.sql, затем запусти этот батник')
    return 0
}

function Close-RelayProfileSession {
    <# Штатное закрытие сессии: один профиль или все сразу. #>
    param([switch]$All)
    if ($All) { Send-AllRelayBye; return 'все профили' }
    try { Send-Bye } catch { }
    Set-Session -Open $false
    return ('профиль ' + $script:ProfileName)
}

function Invoke-RelayProfileAdd {
    Head 'новый профиль'
    return (Add-RelayProfileLauncher -Name $Profile)
}
