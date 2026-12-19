@echo off
title Install Strata
rem Checks install.ps1's SHA-256 (pinned digest and SHA256SUMS.txt) before running it.
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Install-Strata.ps1" %*
echo.
pause
