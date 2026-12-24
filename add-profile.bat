@echo off
rem relay - create a launcher for one Supabase project profile. ASCII only.
setlocal
cd /d "%~dp0"
if "%~1"=="" goto usage
if not exist "bridge\bridge.ps1" goto nocode
powershell -NoProfile -ExecutionPolicy Bypass -File "bridge\bridge.ps1" profile-add -Profile "%~1"
goto end
:usage
echo.
echo   relay: usage: add-profile.bat ^<name^>
echo   example: add-profile.bat work
pause
goto end
:nocode
echo.
echo   relay: bridge.ps1 not found here.
pause
:end
endlocal
