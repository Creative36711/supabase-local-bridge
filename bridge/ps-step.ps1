#Requires -Version 5.1
param([Parameter(Mandatory = $true)][string]$ConfigPath)

$ErrorActionPreference = 'Continue'
$global:LASTEXITCODE = 0
try {
    [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
    $cfg = ConvertFrom-Json ([IO.File]::ReadAllText($ConfigPath, [Text.Encoding]::UTF8))
    $RelayHome = $cfg.home
    $RelayRoot = $cfg.root
    $RelayVersion = $cfg.version
    $RelayHost = $cfg.host
    $RelayTask = $cfg.task
    foreach ($property in $cfg.vars.PSObject.Properties) {
        try { Set-Variable -Name $property.Name -Value $property.Value -Scope Script } catch { }
    }

    $failed = $false
    $items = @()
    try {
        $block = [ScriptBlock]::Create([string]$cfg.code)
        $items = @(& $block 2>&1)
        foreach ($item in $items) {
            if ($item -is [Management.Automation.ErrorRecord] -and
                [string]$item.FullyQualifiedErrorId -notlike 'NativeCommandError*') { $failed = $true }
        }
        if (-not $failed -and $LASTEXITCODE -ne 0) {
            $failed = $true
            $items += ('[native exit code: ' + $LASTEXITCODE + ']')
        }
    } catch {
        $failed = $true
        $items = @($_ | Out-String)
    }

    if ($items.Count -gt 0) {
        $text = ($items | Out-String -Width 220)
        if ($text) { [Console]::Out.WriteLine($text.TrimEnd()) }
    }
    if ($failed) { exit 1 } else { exit 0 }
} catch {
    [Console]::Error.WriteLine(($_ | Out-String))
    exit 1
}
