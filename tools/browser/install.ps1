# Один раз на ПК: поставить Node-зависимость и браузеры для tools\browser\agent.mjs.
# Запуск:  powershell -ExecutionPolicy Bypass -File tools\browser\install.ps1
# Повторный запуск безопасен. Ключей и аккаунтов здесь нет.
param([switch]$NoBrowser)

$ErrorActionPreference = 'Stop'

$browserDir = Join-Path $env:USERPROFILE 'relay\browser'
$agentFile  = Join-Path $PSScriptRoot 'agent.mjs'
$logFile    = Join-Path $browserDir 'install.log'

if (-not (Test-Path $agentFile)) { throw ('нет agent.mjs: ' + $agentFile) }

$node = Get-Command node -ErrorAction SilentlyContinue
if (-not $node) {
    throw 'не найден node: поставьте Node.js LTS (nodejs.org) и повторите'
}

New-Item -ItemType Directory -Force -Path $browserDir | Out-Null
$pkgFile = Join-Path $browserDir 'package.json'
if (-not (Test-Path $pkgFile)) {
    Set-Content -Path $pkgFile -Encoding ASCII -Value '{ "name": "relay-browser", "private": true }'
}

# Вывод npm уходит в файл: иначе прогресс-бар в stderr выглядит как ошибка шага,
# а в ответ шага должно попадать только итоговое слово.
function Invoke-Quiet {
    param([string]$Command, [string]$What)
    & cmd.exe /c ($Command + ' > "' + $logFile + '" 2>&1')
    if ($LASTEXITCODE -ne 0) {
        $tail = ''
        if (Test-Path $logFile) { $tail = ((Get-Content $logFile -Tail 6) -join ' | ') }
        throw ($What + ' вернул ' + $LASTEXITCODE + ': ' + $tail)
    }
}

Push-Location $browserDir
try {
    Invoke-Quiet 'npm install playwright --no-audit --no-fund --loglevel error' 'npm install'
    if (-not $NoBrowser) {
        Invoke-Quiet 'npx --yes playwright install chromium firefox' 'playwright install'
    }
} finally {
    Pop-Location
}

Write-Host ('node ' + (& node --version) + '; зависимости: ' + $browserDir)
Write-Host 'проверка:'
& node $agentFile --self
