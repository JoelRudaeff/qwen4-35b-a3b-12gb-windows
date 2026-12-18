@echo off
title Qwen4 agent (OpenCode on Strata)
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Open-Agent.ps1"
echo.
pause
