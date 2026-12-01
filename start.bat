@echo off
rem relay - one click start. ASCII only: cmd + chcp + UTF-8 = broken output,
rem so every human-readable message lives in bridge.ps1.
setlocal
cd /d "%~dp0"

if not exist "bridge\bridge.ps1" goto download
goto run

:download
echo.
echo   relay: code not found in this folder, downloading...
powershell -NoProfile -ExecutionPolicy Bypass -Command "$ProgressPreference='SilentlyContinue'; $zip=Join-Path $env:TEMP 'relay-src.zip'; $dst=Join-Path $env:TEMP 'relay-src-dl'; Invoke-WebRequest 'https://codeload.github.com/Creative36711/supabase-local-bridge/zip/refs/heads/main' -OutFile $zip -UseBasicParsing; if (Test-Path $dst) { Remove-Item $dst -Recurse -Force }; Expand-Archive $zip $dst -Force; $root=(Get-ChildItem $dst -Directory | Select-Object -First 1).FullName; Copy-Item (Join-Path $root '*') (Get-Location).Path -Recurse -Force"
if not exist "bridge\bridge.ps1" goto failed

:run
powershell -NoProfile -ExecutionPolicy Bypass -File "bridge\bridge.ps1" setup
if errorlevel 1 goto failed
powershell -NoProfile -ExecutionPolicy Bypass -File "bridge\bridge.ps1" run
pause
goto end

:failed
echo.
echo   relay: start failed.
echo   log: %USERPROFILE%\relay\logs\bridge.log
pause

:end
endlocal
