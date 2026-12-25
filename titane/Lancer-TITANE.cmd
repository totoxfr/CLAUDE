@echo off
rem Relance en administrateur puis ouvre TITANE. ExecutionPolicy ne vaut que pour cette fenetre.
fltmc >nul 2>&1
if errorlevel 1 (
  set "TITANE_SELF=%~f0"
  powershell.exe -NoProfile -Command "Start-Process -FilePath $env:TITANE_SELF -Verb RunAs"
  exit /b
)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0TITANE.ps1" %*
echo.
pause
