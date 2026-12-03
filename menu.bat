@echo off
rem Double-click entry for menu.ps1. Runs it with PowerShell 7 when installed, else the built-in
rem Windows PowerShell 5.1. Extra arguments pass through to menu.ps1, e.g.
rem   menu.bat -Action status
rem   menu.bat -Action build-vision -Force
setlocal
chcp 65001 >nul
cd /d "%~dp0"
set "PS=powershell.exe"
where pwsh.exe >nul 2>nul && set "PS=pwsh.exe"
"%PS%" -NoProfile -ExecutionPolicy Bypass -File "%~dp0menu.ps1" %*
set "RC=%ERRORLEVEL%"
rem Opened by double-click (cmd launched this file by path): keep the window until a key is pressed,
rem so a failed start-up never flashes past. Started from a console: just return the code.
echo %cmdcmdline% | find /i "%~f0" >nul && (
  echo.
  echo menu ended, exit code %RC%.
  pause
)
exit /b %RC%
