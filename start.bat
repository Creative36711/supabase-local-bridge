@echo off
rem relay - one click start. ASCII only: cmd + chcp + UTF-8 = broken output,
rem so every human-readable message lives in bridge.ps1.
setlocal
cd /d "%~dp0"
set "RELAY_PROFILE=%~1"
if "%~1"=="" set "RELAY_PROFILE=default"

if not exist "bridge\bridge.ps1" goto download
goto update

:download
echo.
echo   relay: code not found in this folder, downloading...
powershell -NoProfile -ExecutionPolicy Bypass -Command "$ProgressPreference='SilentlyContinue'; $zip=Join-Path $env:TEMP 'relay-src.zip'; $dst=Join-Path $env:TEMP 'relay-src-dl'; Invoke-WebRequest 'https://codeload.github.com/Creative36711/supabase-local-bridge/zip/refs/heads/main' -OutFile $zip -UseBasicParsing; if (Test-Path $dst) { Remove-Item $dst -Recurse -Force }; Expand-Archive $zip $dst -Force; $root=(Get-ChildItem $dst -Directory | Select-Object -First 1).FullName; Copy-Item (Join-Path $root '*') (Get-Location).Path -Recurse -Force"
if not exist "bridge\bridge.ps1" goto failed

:update
rem Check the repository and bring this copy to it: newer files in, vanished
rem files out. Offline or GitHub blocked is not an error - the start continues
rem on the code that is already here, so this step never stops the launch.
powershell -NoProfile -ExecutionPolicy Bypass -File "bridge\bridge.ps1" auto -Profile "%RELAY_PROFILE%"

:setup
powershell -NoProfile -ExecutionPolicy Bypass -File "bridge\bridge.ps1" setup -Profile "%RELAY_PROFILE%"
if errorlevel 1 goto repair

:run
powershell -NoProfile -ExecutionPolicy Bypass -File "bridge\bridge.ps1" run -Profile "%RELAY_PROFILE%"
pause
goto end

:repair
rem The freshly updated code failed setup. Roll the core back to the version
rem that was running before the update and try once more.
echo.
echo   relay: setup failed, rolling back to the previous version...
powershell -NoProfile -ExecutionPolicy Bypass -File "bridge\bridge.ps1" restore -Profile "%RELAY_PROFILE%"
if errorlevel 1 goto failed
powershell -NoProfile -ExecutionPolicy Bypass -File "bridge\bridge.ps1" setup -Profile "%RELAY_PROFILE%"
if errorlevel 1 goto failed
goto run

:failed
echo.
echo   relay: start failed.
echo   log: see status.bat for the active profile path
pause

:end
endlocal
