@echo off
title Qwen4 - make llama.cpp the default engine and start it
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Qwen4-Llama.ps1" -Mode EngineLlama %*
echo.
pause
