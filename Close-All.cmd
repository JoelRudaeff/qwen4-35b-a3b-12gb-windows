@echo off
title Qwen4 - close everything (agent web page + engine)
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\Close-All.ps1"
echo.
pause
