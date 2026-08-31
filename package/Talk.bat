@echo off
title Local Voice Assistant - Talk
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0talk.ps1" %*
echo.
echo Press any key to close this window.
pause >nul
