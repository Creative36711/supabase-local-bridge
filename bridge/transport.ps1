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

function ConvertTo-RelaySafeJson {
    <# ConvertTo-Json экранирует управляющие символы и может экранировать
       одиночные UTF-16 суррогаты. Чистим и сырые символы, и их \uXXXX форму
       до UTF-8/RPC, сохраняя корректные пары суррогатов. #>
    param([AllowNull()][string]$Json)
    if ($null -eq $Json) { return '' }
    $safe = ConvertTo-RelaySafeText $Json
    $safe = [regex]::Replace($safe, '(?<!\\)\\uD[89AB][0-9A-F]{2}(?!\\uD[C-F][0-9A-F]{2})', '?', [Text.RegularExpressions.RegexOptions]::IgnoreCase)
    $safe = [regex]::Replace($safe, '(?<!\\)(?<!\\uD[89AB][0-9A-F]{2})\\uD[C-F][0-9A-F]{2}', '?', [Text.RegularExpressions.RegexOptions]::IgnoreCase)
    $safe = [regex]::Replace($safe, '(?<!\\)\\u00(?:0[0-8B]|0C|0E-1F)', '?', [Text.RegularExpressions.RegexOptions]::IgnoreCase)
    $safe = [regex]::Replace($safe, '(?<!\\)\\uFFFD', '?', [Text.RegularExpressions.RegexOptions]::IgnoreCase)
    return $safe
}

function Limit-RelayOutput {
    <# Обрезает текст строго под предел $Limit, включая пометку об обрезке.
       Пометка внутри предела обязательна: relay_step в БД режет вывод
       left(...,20000), и пометка снаружи предела была бы срезана молча,
       оставив обрезанный текст без следа обрезки. Граница обрезки не
       разрезает суррогатную пару: висячий высокий суррогат в конце
       оставленного префикса отбрасывается, иначе пара превратилась бы в
       одиночный суррогат, который санитайзер потом заменил бы на '?'.
       -WasTruncated: текст уже обрезан раньше (хвост лога), хотя его длина
       в пределе, — пометку всё равно поставить внутри предела. #>
    param([AllowNull()][string]$Text, [int]$Limit, [switch]$WasTruncated)
    if ($null -eq $Text -or $Text.Length -eq 0) { return [string]$Text }
    $marker = "`n...[обрезано]"
    if ($Limit -le 0) { $Limit = 20000 }
    if ($Text.Length -le $Limit -and -not $WasTruncated) { return $Text }
    if ($Limit -le $marker.Length) { return $marker.Substring(0, $Limit) }
    $keep = [Math]::Min($Text.Length, $Limit - $marker.Length)
    if ($keep -gt 0 -and $keep -lt $Text.Length) {
        $lastKept = [int][char]$Text[$keep - 1]
        if ($lastKept -ge 0xD800 -and $lastKept -le 0xDBFF) { $keep-- }
    }
    return $Text.Substring(0, $keep) + $marker
}

function Get-RelayStepOutputLimit {
    <# Предел журнала relay_steps. Синхронен с relay_step в db/channel.sql и
       db/multi-pc.sql: left(coalesce(p_output, ''), 20000). Менять только вместе
       с БД — иначе мост будет писать больше, чем БД готова хранить. #>
    if ($script:MaxStepOutput) { return [int]$script:MaxStepOutput }
    return 20000
}

function Get-RelayResultOutputLimit {
    <# Прежний предел компактного result.output и локального steps[].output.
       Вызывающая сторона не должна неожиданно получить больше, чем раньше. #>
    if ($script:MaxOutput) { return [int]$script:MaxOutput }
    return 6000
}

function ConvertTo-CompactTaskResult {
    <# Полный результат нужен локальным проверкам, но в relay_tasks.result он
       дублировал relay_steps. В канал уходит сводка: статус, машина, времена,
       короткий список шагов, id заданий и вывод последнего/ошибочного шага
       (прежний предел result.output — 6000, с пометкой об обрезке внутри
       предела). Остальные шаги читаются из relay_steps по task_id, где вывод
       шага хранится до предела журнала (20000). Это обрезанный вывод, а не
       полный: обрезка всегда помечена ...[обрезано]. #>
    param($Result)
    if ($null -eq $Result) { return $null }
    $steps = @()
    $output = ''
    foreach ($s in @($Result.steps)) {
        if ($null -eq $s) { continue }
        $item = [ordered]@{ action = [string]$s.action; status = [string]$s.status }
        if ($s.title) { $item.title = [string]$s.title }
        if ($s.job) { $item.job = [string]$s.job }
        if ($null -ne $s.ms) { $item.ms = [int]$s.ms }
        $steps += $item
        $text = [string]$s.output
        if ($text) { $output = $text }
    }
    $compact = [ordered]@{
        host    = [string]$Result.host
        agent   = [string]$Result.agent
        started = [string]$Result.started
        finished = [string]$Result.finished
        status  = [string]$Result.status
        steps   = $steps
    }
    if ($Result.jobs) { $compact.jobs = $Result.jobs }
    if ($output) {
        $compact.output = Limit-RelayOutput $output (Get-RelayResultOutputLimit)
    }
    return $compact
}

function Send-StepLog {
    param([string]$TaskId, [string]$Action, [string]$Status, [string]$Output, [int]$Ms, [string]$Title = '')
    # Защитная обрезка на самой записи: ни один вызывающий код не должен
    # прислать в журнал больше предела БД и остаться без пометки об обрезке.
    $Output = Limit-RelayOutput $Output (Get-RelayStepOutputLimit)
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
        $json = ConvertTo-Json -InputObject $script:PendingReports -Depth 30
        $json = ConvertTo-RelaySafeJson $json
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

