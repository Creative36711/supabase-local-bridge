@echo off
rem relay - stop the session. ASCII only.
setlocal
cd /d "%~dp0"
if not exist "bridge\bridge.ps1" (
    echo   relay: bridge.ps1 not found here.
    pause
    exit /b 1
)
powershell -NoProfile -ExecutionPolicy Bypass -File "bridge\bridge.ps1" stop %*
if errorlevel 1 goto failed
goto end
:failed
echo.
echo   relay: stop reported a problem.
pause
:end
endlocal
