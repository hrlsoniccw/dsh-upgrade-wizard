@echo off
chcp 65001 >nul
setlocal
title DeepSeek Harness Upgrade Wizard

rem Double-click launcher for dsh-upgrade-gui.ps1
rem ASCII only: cmd.exe parses this file in the ANSI code page.
rem start /b + -WindowStyle Hidden hides the console; the wizard window shows instead.

cd /d "%USERPROFILE%\Desktop"

set "PS=pwsh"
where pwsh >nul 2>&1 || set "PS=powershell"

start "" /b %PS% -NoLogo -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "%~dp0dsh-upgrade-gui.ps1" %*
exit