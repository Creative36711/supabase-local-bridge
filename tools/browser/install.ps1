# Один раз на ПК: поставить Node-зависимость и браузер для tools\browser\agent.mjs.
# Запуск:  powershell -ExecutionPolicy Bypass -File tools\browser\install.ps1
# Повторный запуск безопасен. Ключей и аккаунтов здесь нет.
param([switch]$NoBrowser)

$ErrorActionPreference = 'Stop'

$browserDir = Join-Path $env:USERPROFILE 'relay\browser'
$agentFile  = Join-Path $PSScriptRoot 'agent.mjs'

if (-not (Test-Path $agentFile)) { throw ('нет agent.mjs: ' + $agentFile) }

$node = Get-Command node -ErrorAction SilentlyContinue
if (-not $node) {
    throw 'не найден node. Поставьте Node.js LTS (nodejs.org), затем повторите.'
}
Write-Host ('node: ' + (& node --version))

New-Item -ItemType Directory -Force -Path $browserDir | Out-Null
$pkgFile = Join-Path $browserDir 'package.json'
if (-not (Test-Path $pkgFile)) {
    Set-Content -Path $pkgFile -Encoding ASCII -Value '{ "name": "relay-browser", "private": true }'
}

Push-Location $browserDir
try {
    Write-Host 'ставлю playwright (это ~50 МБ, один раз)...'
    & npm install playwright --no-audit --no-fund --loglevel error
    if ($LASTEXITCODE -ne 0) { throw ('npm install вернул ' + $LASTEXITCODE) }

    if (-not $NoBrowser) {
        Write-Host 'скачиваю chromium (~130 МБ, один раз)...'
        & npx --yes playwright install chromium
        if ($LASTEXITCODE -ne 0) { throw ('playwright install вернул ' + $LASTEXITCODE) }
    }
} finally {
    Pop-Location
}

Write-Host ''
Write-Host 'проверка:'
& node $agentFile --self
if ($LASTEXITCODE -ne 0) { Write-Host 'браузер пока не готов — смотрите строку выше' }
Write-Host ''
Write-Host ('зависимости: ' + $browserDir)
Write-Host 'профиль входа создастся сам при первом заказе (launchPersistentContext).'
