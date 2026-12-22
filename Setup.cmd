@echo off
rem Double-click to install nominal. The window stays open so you can read what happened.
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0install.ps1" %*
if errorlevel 1 echo The installation did not finish. See the messages above.
echo.
pause
