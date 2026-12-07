@echo off
rem Laptop Wi-Fi rescue: report + remote-command agent. Double-click to run.
cd /d "%~dp0"
net session >nul 2>&1
if errorlevel 1 (
  echo Asking for administrator rights - needed for the full Wi-Fi report...
  powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
  exit /b
)
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0diag.ps1" -Agent
echo.
pause
