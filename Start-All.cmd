@echo off
title Qwen4 - start everything (Strata + agent web page)
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\Start-All.ps1"
echo.
pause
