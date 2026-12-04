@echo off
rem Installs the imaging content service on this server, so WinPE can load the deployment over HTTP.
rem On the server that holds the content root: right-click this file, then Run as administrator.
net session >nul 2>&1
if errorlevel 1 (
    echo Run this as administrator: right-click Install-ContentService.cmd, then Run as administrator.
    pause
    exit /b 1
)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Install-ContentService.ps1"
pause
