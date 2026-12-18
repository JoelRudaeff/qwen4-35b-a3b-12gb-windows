@echo off
title Qwen4 Agent tools ON - llama.cpp
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Qwen4-Llama.ps1" -Mode AgentOn %*
echo.
pause
