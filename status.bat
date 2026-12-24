@echo off
rem relay - show state. ASCII only.
setlocal
cd /d "%~dp0"
if not exist "bridge\bridge.ps1" (
    echo   relay: bridge.ps1 not found here.
    pause
    exit /b 1
)
powershell -NoProfile -ExecutionPolicy Bypass -File "bridge\bridge.ps1" status %*
echo.
pause
endlocal
