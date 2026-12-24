# Метаданные и идентичность ПК — часть протокола канала, не новые шаги.
function Initialize-ComputerIdentity {
    $script:MachineName = $script:HostId
    $identityPath = Join-Path $script:HomeDir 'host.id'
    $saved = (Read-Text $identityPath).Trim()
    if ($saved) { $script:HostId = $saved; return }
    # Совместимость: уже зарегистрированные ПК продолжают работать под старым id.
    if (Get-Token) { return }
    $suffix = ''
    if ($script:ProfileName -and $script:ProfileName -ne 'default') {
        $suffix = '-' + $script:ProfileName.Substring(0, [Math]::Min(12, $script:ProfileName.Length))
    }
    # 30 + '-' + 32 = 63: укладываемся в лимит relay_hosts.hostname (64).
    $prefix = $script:MachineName
    $maxBase = 30 - $suffix.Length
    if ($prefix.Length -gt $maxBase) { $prefix = $prefix.Substring(0, $maxBase) }
    $script:HostId = $prefix + $suffix + '-' + [guid]::NewGuid().ToString('N')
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
    # Схема БД: здесь только последний известный ответ, без сети. Агент видит
    # расхождение (schema_db < schema_need) и понимает, что пора применить SQL.
    # -1 значит «неизвестно» — это не то же самое, что 0 («старая схема»).
    $schemaDb = -1
    $schemaAt = ''
    $schemaNeed = 0
    if ($script:SchemaNeed) { $schemaNeed = [int]$script:SchemaNeed }
    if (Get-Command Read-RelaySchemaCached -ErrorAction SilentlyContinue) {
        try {
            $cached = Read-RelaySchemaCached
            if ($cached) { $schemaDb = [int]$cached.db; $schemaAt = [string]$cached.at }
        } catch { }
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
        schema_need = $schemaNeed
        schema_db = $schemaDb
        schema_checked = $schemaAt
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
