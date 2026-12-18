@echo off
title Qwen4 Agent tools OFF - llama.cpp
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Qwen4-Llama.ps1" -Mode AgentOff %*
echo.
pause
