<#
.SYNOPSIS
    Start everything for Qwen4 on Strata (Start-All.cmd):
    1. makes Strata the default engine and starts it on port 8081 (stops llama.cpp first);
       skipped if Strata is already running
    2. starts the OpenCode agent web page (127.0.0.1 only) and opens its one-time sign-in link
    Close-All.cmd stops all of it again.
#>
$ErrorActionPreference = 'Stop'
$here = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }

function Test-StrataUp {
    try { return ((Invoke-WebRequest -Uri 'http://127.0.0.1:8081/health' -UseBasicParsing -TimeoutSec 5).StatusCode -eq 200) } catch { return $false }
}

Write-Host '== 1/2 Qwen4 engine (Strata)' -ForegroundColor Cyan
if (Test-StrataUp) { Write-Host 'Strata is already running on port 8081.' -ForegroundColor Green }
else {
    Write-Host 'Close big apps (Chrome, games, Wallpaper Engine) first for full speed: Strata keeps ~14 GB of the model in RAM.' -ForegroundColor Yellow
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $here 'Qwen4-Llama.ps1') -Mode EngineStrata
    if ($LASTEXITCODE -ne 0 -or -not (Test-StrataUp)) { Write-Host 'Strata did not start; see the messages above. Nothing else was started.' -ForegroundColor Red; exit 1 }
}

Write-Host ''
Write-Host '== 2/2 Agent web page (OpenCode)' -ForegroundColor Cyan
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $here 'Open-Agent.ps1')
if ($LASTEXITCODE -ne 0) { Write-Host 'The agent web page did not start; Strata is still running (Close-All.cmd stops it).' -ForegroundColor Red; exit 1 }
Write-Host ''
Write-Host 'All running: Strata API http://127.0.0.1:8081/v1, agent page open in your browser. Close-All.cmd stops everything.' -ForegroundColor Green
exit 0
