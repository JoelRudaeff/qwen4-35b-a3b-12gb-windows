@echo off
title Qwen4 Tune - llama.cpp
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Qwen4-Llama.ps1" -Mode Tune %*
echo.
pause
