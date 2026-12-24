@echo off
rem relay - pull the newest code. ASCII only.
setlocal
cd /d "%~dp0"
if not exist "bridge\bridge.ps1" (
    echo   relay: bridge.ps1 not found here.
    pause
    exit /b 1
)
powershell -NoProfile -ExecutionPolicy Bypass -File "bridge\bridge.ps1" update %*
echo.
pause
endlocal
