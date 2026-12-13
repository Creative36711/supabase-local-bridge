# Имена и номера кодовых страниц .NET. Код 0 зависит от системы.
function Resolve-ChildEncoding {
    param($Value, [string]$Field, [Text.Encoding]$Default = [Text.Encoding]::UTF8)
    if ($null -eq $Value) { return $Default }
    try {
        if ($Value -is [string] -or $Value -is [int] -or $Value -is [long]) {
            $name = ([string]$Value).Trim()
            if ($name -match '^(?:cp)?([0-9]+)$') {
                $number = [int]$Matches[1]
                if ($number -gt 0) { return [Text.Encoding]::GetEncoding($number) }
            } elseif ($name) {
                return [Text.Encoding]::GetEncoding($name)
            }
        }
    } catch {
        throw ("Invalid {0}: {1}" -f $Field, $_.Exception.Message)
    }
    throw ("Invalid {0}: expected encoding name or positive code page" -f $Field)
}

function Invoke-Child {
    <# Запуск программы с таймаутом. Чтение потоков асинхронное: если читать
       синхронно, процесс с большим выводом заполнит буфер и повиснет.
       Возвращает код возврата, stdout, stderr и признак таймаута. #>
    param(
        [string]$File,
        [string]$Arguments = '',
        [int]$TimeoutSec = 120,
        [string]$WorkDir = '',
        [hashtable]$EnvVars = $null,
        [Text.Encoding]$OutputEncoding = [Text.Encoding]::UTF8,
        [Text.Encoding]$ErrorEncoding = [Text.Encoding]::UTF8
    )
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $File
    $psi.Arguments = $Arguments
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = $OutputEncoding
    $psi.StandardErrorEncoding = $ErrorEncoding
    if ($WorkDir) { $psi.WorkingDirectory = $WorkDir }
    if ($EnvVars) {
        foreach ($k in $EnvVars.Keys) {
            if ($psi.EnvironmentVariables.ContainsKey($k)) { $psi.EnvironmentVariables[$k] = [string]$EnvVars[$k] }
            else { $psi.EnvironmentVariables.Add($k, [string]$EnvVars[$k]) }
        }
    }
    $p = New-Object Diagnostics.Process
    $p.StartInfo = $psi
    $started = Get-Date
    $null = $p.Start()
    $outTask = $p.StandardOutput.ReadToEndAsync()
    $errTask = $p.StandardError.ReadToEndAsync()
    $timedOut = $false
    $lastPulse = Get-Date
    while (-not $p.WaitForExit(1000)) {
        if (((Get-Date) - $started).TotalSeconds -ge [Math]::Max(1, $TimeoutSec)) { break }
        if ($script:RemoteExecution -and ((Get-Date) - $lastPulse).TotalSeconds -ge 25) {
            try { Send-Hello | Out-Null } catch { Log ('heartbeat: ' + $_.Exception.Message) 'warn' }
            $lastPulse = Get-Date
        }
    }
    $readError = ''
    if (-not $p.HasExited) {
        $timedOut = $true
        try { $p.Kill() } catch { $readError = $_.Exception.Message }
        if (-not $p.WaitForExit(1500)) { $readError = 'process exit not confirmed' }
    }
    # Потомок может удерживать открытый канал после выхода родителя.
    # Не обращаемся к Result, пока чтение не завершено.
    $remaining = [Math]::Max(1000.0, ($TimeoutSec * 1000.0) - ((Get-Date) - $started).TotalMilliseconds)
    $waitMs = [int][Math]::Min(2147483647.0, $remaining)
    try {
        if (-not [Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]]@($outTask, $errTask), $waitMs)) {
            $timedOut = $true
            $readError += ' output stream still open; incomplete output'
        }
    } catch { $readError += $_.Exception.Message }
    $out = ''
    $err = ''
    if ($outTask.Status -eq 'RanToCompletion') { $out = $outTask.Result }
    if ($errTask.Status -eq 'RanToCompletion') { $err = $errTask.Result }
    $code = $null
    try { $code = $p.ExitCode } catch { }
    $ms = [int]((Get-Date) - $started).TotalMilliseconds
    try { $p.Dispose() } catch { }
    return @{ code = $code; out = $out; err = $err; ms = $ms; timedout = $timedOut; readError = $readError }
}
