@echo off
rem Installs the imaging agent on this PC, for a PC the console cannot reach.
rem Right-click this file, then Run as administrator. It runs Install-RemoteAgent.ps1 -Here from the same folder.
net session >nul 2>&1
if errorlevel 1 (
    echo Run this as administrator: right-click Install-Agent.cmd, then Run as administrator.
    pause
    exit /b 1
)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Install-RemoteAgent.ps1" -Here -WaitMinutes 6
pause
