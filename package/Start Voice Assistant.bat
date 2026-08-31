@echo off
title Local Voice Assistant
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0start-voice-assistant.ps1" %*
echo.
echo Press any key to close this window.
pause >nul
