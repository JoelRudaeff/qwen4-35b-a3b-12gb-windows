<#
.SYNOPSIS
    Close the OpenCode agent web page that Open-Agent.cmd started: stops OpenCode's background
    service (127.0.0.1). The model engine keeps running; Stop-Qwen4.cmd stops that and frees the GPU.
    OpenCode windows you opened yourself in a terminal are not killed, only listed.
#>
param([switch]$NoEngineHint)
$ErrorActionPreference = 'Stop'
$oc = Get-ChildItem (Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Packages') -Recurse -Filter 'opencode.exe' -ErrorAction SilentlyContinue |
    Where-Object { $_.FullName -match 'Anomaly\.OpenCode_' } | Select-Object -First 1 -ExpandProperty FullName
if (-not $oc) { Write-Host 'OpenCode is not installed; nothing to close.' -ForegroundColor Yellow; exit 0 }

$prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
$status = (& cmd.exe /d /s /c ('""' + $oc + '" service status < NUL 2>&1"') | Out-String).Trim()
if ($status -notmatch 'http://127\.0\.0\.1:\d+') {
    Write-Host 'The OpenCode service is not running.' -ForegroundColor Green
}
else {
    Write-Host ('Stopping the OpenCode service ({0})...' -f $status)
    $out = (& cmd.exe /d /s /c ('""' + $oc + '" service stop < NUL 2>&1"') | Out-String).Trim()
    if ($out) { Write-Host $out }
    Start-Sleep -Seconds 2
    $after = (& cmd.exe /d /s /c ('""' + $oc + '" service status < NUL 2>&1"') | Out-String).Trim()
    if ($after -match 'http://127\.0\.0\.1:\d+') { Write-Host ('OpenCode service still running: {0}' -f $after) -ForegroundColor Red; $ErrorActionPreference = $prev; exit 1 }
    Write-Host 'OpenCode service stopped. The agent web page no longer works until Open-Agent.cmd is run again.' -ForegroundColor Green
}
$ErrorActionPreference = $prev

$left = @(Get-Process -Name 'opencode' -ErrorAction SilentlyContinue | Where-Object { $_.Path -ieq $oc })
if ($left.Count -gt 0) {
    Write-Host ('{0} other OpenCode window(s) still open (pid {1}); close them yourself if you want.' -f $left.Count, (($left | ForEach-Object { $_.Id }) -join ', ')) -ForegroundColor Yellow
}
if (-not $NoEngineHint) { Write-Host 'The Qwen4 engine is still running; Stop-Qwen4.cmd stops it and frees the GPU.' }
exit 0
