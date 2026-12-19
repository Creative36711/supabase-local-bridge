#Requires -Version 5.1
<#
    transport.ps1 — сериализация безопасного вывода и локальная очередь отчётов.
    Канал остаётся в bridge.ps1; этот модуль защищает JSON и сохраняет отчёты,
    которые не удалось доставить до разрыва сети/закрытия окна.
#>
function ConvertTo-RelaySafeText {
    <# Защищает сериализацию JSON от некорректных UTF-16 кодовых единиц.
       Сохраняет корректные пары, заменяет одиночные суррогаты, replacement
       chars и управляющие символы кроме TAB/CR/LF. #>
    param([AllowNull()][string]$Text)
    if ($null -eq $Text -or $Text.Length -eq 0) { return [string]$Text }
    $builder = New-Object Text.StringBuilder
    for ($i = 0; $i -lt $Text.Length; $i++) {
        $code = [int][char]$Text[$i]
        if ($code -ge 0xD800 -and $code -le 0xDBFF) {
            if (($i + 1) -lt $Text.Length) {
                $next = [int][char]$Text[$i + 1]
                if ($next -ge 0xDC00 -and $next -le 0xDFFF) {
                    [void]$builder.Append($Text[$i])
                    [void]$builder.Append($Text[$i + 1])
                    $i++
                    continue
                }
            }
            [void]$builder.Append('?')
            continue
        }
        if (($code -ge 0xDC00 -and $code -le 0xDFFF) -or $code -eq 0xFFFD -or
            ($code -lt 0x20 -and $code -notin @(9, 10, 13))) {
            [void]$builder.Append('?')
            continue
        }
        [void]$builder.Append($Text[$i])
    }
    return $builder.ToString()
}

function ConvertTo-RelaySafeValue {
    <# Санитизирует рекурсивно все строки RPC, включая result и ошибки шагов. #>
    param($Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [string]) { return (ConvertTo-RelaySafeText $Value) }
    if ($Value -is [Collections.IDictionary]) {
        $copy = @{}
        foreach ($key in $Value.Keys) { $copy[[string]$key] = ConvertTo-RelaySafeValue $Value[$key] }
        return $copy
    }
    if ($Value -is [Collections.IList]) {
        $copy = New-Object object[] $Value.Count
        for ($i = 0; $i -lt $Value.Count; $i++) { $copy[$i] = ConvertTo-RelaySafeValue $Value[$i] }
        return ,$copy
    }
    if ($Value -is [pscustomobject]) {
        $copy = @{}
        foreach ($property in $Value.PSObject.Properties) { $copy[$property.Name] = ConvertTo-RelaySafeValue $property.Value }
        return $copy
    }
    return $Value
}

function Send-StepLog {
    param([string]$TaskId, [string]$Action, [string]$Status, [string]$Output, [int]$Ms, [string]$Title = '')
    try {
        $stepTitle = $null
        if ($Title) { $stepTitle = $Title }
        return (Invoke-Rpc -Fn 'relay_step' -Body @{
            p_token  = (Get-Token)
            p_host   = $script:HostId
            p_task   = $TaskId
            p_action = $Action
            p_status = $Status
            p_output = $Output
            p_ms     = $Ms
            p_title  = $stepTitle
        })
    } catch { Log ('step log: ' + $_.Exception.Message) 'warn'; return $null }
}

function Get-PendingReportsPath {
    return (Join-Path $script:HomeDir 'pending-reports.json')
}

function Save-PendingReports {
    <# Результат может включать весь список шагов, поэтому сохраняем его локально
       до успешного ответа сервера и переживаем закрытие/перезапуск окна. #>
    $path = Get-PendingReportsPath
    if (-not $script:PendingReports -or @($script:PendingReports).Count -eq 0) {
        try { if ([IO.File]::Exists($path)) { [IO.File]::Delete($path) } } catch { }
        return
    }
    try {
        $safe = ConvertTo-RelaySafeValue @($script:PendingReports)
        $json = ConvertTo-Json -InputObject $safe -Depth 30
        Write-Text -Path $path -Text $json
    } catch { Log ('pending reports не сохранены: ' + $_.Exception.Message) 'warn' }
}

function Load-PendingReports {
    $path = Get-PendingReportsPath
    if (-not [IO.File]::Exists($path)) { $script:PendingReports = @(); return }
    $saved = Read-Json $path
    if ($null -eq $saved) { $script:PendingReports = @(); return }
    $script:PendingReports = @($saved)
}

