# Метаданные и идентичность ПК — часть протокола канала, не новые шаги.
function Initialize-ComputerIdentity {
    $script:MachineName = $script:HostId
    $identityPath = Join-Path $script:HomeDir 'host.id'
    $saved = (Read-Text $identityPath).Trim()
    if ($saved) { $script:HostId = $saved; return }
    # Совместимость: уже зарегистрированные ПК продолжают работать под старым id.
    if (Get-Token) { return }
    $prefix = $script:MachineName
    if ($prefix.Length -gt 30) { $prefix = $prefix.Substring(0, 30) }
    $script:HostId = $prefix + '-' + [guid]::NewGuid().ToString('N')
    Write-Text -Path $identityPath -Text $script:HostId
}

function Get-ComputerMeta {
    # Инвентаризация без запуска программ и поиска по всему диску.
    $programs = @()
    foreach ($program in @('git', 'python', 'node', 'powershell', 'pwsh')) {
        if (Get-Command $program -ErrorAction SilentlyContinue) { $programs += $program }
    }
    $actions = @('ps', 'python', 'exec', 'download', 'file', 'pull', 'update', 'job')
    foreach ($plugin in @($script:Plugins)) { $actions += @($plugin.actions) }
    # Работающие задания видны агенту заранее: повторять команду вслепую,
    # пока прошлый запуск ещё идёт, нельзя.
    $jobs = @{ running = 0; commands = @() }
    if (Get-Command Get-RelayJobsSummary -ErrorAction SilentlyContinue) {
        try { $jobs = Get-RelayJobsSummary } catch { }
    }
    return @{
        machine_name = $script:MachineName
        user = [string]$env:USERNAME
        root = $script:RepoDir
        home = $script:HomeDir
        plugin_count = @($script:Plugins).Count
        plugins = @($script:Plugins | ForEach-Object { $_.id })
        actions = @($actions | Sort-Object -Unique)
        programs = $programs
        powershell = $PSVersionTable.PSVersion.ToString()
        jobs_running = $jobs.running
        jobs = @($jobs.commands)
        protocol = 3
    }
}

function Register-Computer {
    $credential = Get-Token
    if (-not $credential) {
        $credential = New-Hex 32
        # Сохраняем ДО запроса: потерянный ответ не создаёт потерянный токен.
        Save-Token $credential
    }
    $answer = Invoke-Rpc -Fn 'relay_register' -Body @{
        p_host = $script:HostId; p_token = $credential
        p_os = 'Windows'; p_version = $script:RelayVersion; p_meta = Get-ComputerMeta
    }
    if (-not $answer.ok) { throw ('регистрация ПК: ' + $answer.reason) }
    return $answer
}
