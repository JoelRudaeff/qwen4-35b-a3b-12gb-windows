@echo off
title Set a 32 GB page file on D: (for Strata)
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Set-PageFile.ps1" %*
