<#
.SYNOPSIS
    Close everything for Qwen4 (Close-All.cmd): the OpenCode agent web page, then the engine
    (Strata and llama.cpp), which frees the GPU and the RAM.
    OpenCode windows you opened yourself in a terminal are only listed, not killed.
#>
$here = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }

Write-Host '== 1/2 Agent web page (OpenCode)' -ForegroundColor Cyan
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $here 'Close-Agent.ps1') -NoEngineHint
$agent = $LASTEXITCODE

Write-Host ''
Write-Host '== 2/2 Qwen4 engine (Strata and llama.cpp)' -ForegroundColor Cyan
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $here 'Qwen4-Llama.ps1') -Mode Stop
$engine = $LASTEXITCODE

Write-Host ''
if ($agent -eq 0 -and $engine -eq 0) { Write-Host 'Everything is closed; the GPU and RAM are free.' -ForegroundColor Green; exit 0 }
Write-Host ('Something did not close cleanly (agent {0}, engine {1}); see the messages above.' -f $agent, $engine) -ForegroundColor Red
exit 1
