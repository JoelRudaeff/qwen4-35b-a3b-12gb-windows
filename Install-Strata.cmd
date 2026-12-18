@echo off
title Install Strata
set STRATA_DATA_DIR=D:\Strata
powershell.exe -NoProfile -ExecutionPolicy Bypass -File D:\Strata-dl\install.ps1
echo.
pause
