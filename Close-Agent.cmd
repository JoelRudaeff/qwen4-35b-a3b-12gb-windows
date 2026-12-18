@echo off
title Close the Qwen4 agent (OpenCode)
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Close-Agent.ps1"
echo.
pause
