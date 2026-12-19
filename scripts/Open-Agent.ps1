<#
.SYNOPSIS
    Open the OpenCode agent web page (chat + file/shell tools) backed by Qwen4 on Strata.
    1. starts the default Qwen4 engine if Strata is not answering on :8081
    2. starts OpenCode's background service (listens on 127.0.0.1 only)
    3. prints a one-time sign-in link (valid 5 minutes) and opens it in the browser
    Never uses `opencode pair --remote` (that would expose the agent to the internet).
#>
$ErrorActionPreference = 'Stop'
$here = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
$oc = Get-ChildItem (Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Packages') -Recurse -Filter 'opencode.exe' -ErrorAction SilentlyContinue |
    Where-Object { $_.FullName -match 'Anomaly\.OpenCode_' } | Select-Object -First 1 -ExpandProperty FullName
if (-not $oc) { Write-Host 'OpenCode is not installed. Install it with: winget install --id Anomaly.OpenCode --exact --scope user' -ForegroundColor Red; exit 1 }

function Test-Up([string]$Url) {
    try { return ((Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec 5).StatusCode -eq 200) } catch { return $false }
}

if (-not (Test-Up 'http://127.0.0.1:8081/health')) {
    # OpenCode is set up for Strata. If llama.cpp is the default engine, -Mode Run would load it
    # (15-60 s) and still leave Strata down, so stop here and say how to switch.
    $engine = 'llama'
    $cfgPath = Join-Path (Split-Path -Parent $here) 'qwen4-llama-config.json'
    if (-not (Test-Path $cfgPath)) { $cfgPath = Join-Path $here 'qwen4-llama-config.json' }
    try {
        $cfg = Get-Content -Path $cfgPath -Raw -ErrorAction Stop | ConvertFrom-Json
        if ([string]$cfg.defaultEngine -eq 'strata') { $engine = 'strata' }
    } catch { }
    if ($engine -ne 'strata') {
        Write-Host 'Strata is not running, and the default engine is llama.cpp. OpenCode needs Strata.' -ForegroundColor Red
        Write-Host 'Run scripts\Start-Strata.cmd (makes Strata the default and starts it), or Start-All.cmd, then try again.' -ForegroundColor Yellow
        exit 1
    }
    Write-Host 'Strata is not running; starting it...' -ForegroundColor Cyan
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $here 'Qwen4-Llama.ps1') -Mode Run
    if (-not (Test-Up 'http://127.0.0.1:8081/health')) {
        Write-Host 'Strata did not come up on port 8081. See qwen4-llama.log.' -ForegroundColor Red
        exit 1
    }
}

$prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
# The background service inherits the output handles of whoever starts it; reading them through a
# pipe would wait until the service exits, so its start-up output goes to a temp file instead.
$tmp = Join-Path $env:TEMP ('opencode-start-{0}.txt' -f $PID)
& cmd.exe /d /s /c ('""' + $oc + '" service start < NUL > "' + $tmp + '" 2>&1"')
$url = ''
if (Test-Path $tmp) { $url = (Get-Content $tmp -Raw | Out-String).Trim(); Remove-Item $tmp -Force -ErrorAction SilentlyContinue }
Write-Host ('OpenCode service: {0}' -f $url)
$pair = & cmd.exe /d /s /c ('""' + $oc + '" pair < NUL 2>&1"') | Out-String
$ErrorActionPreference = $prev
$m = [regex]::Match($pair, 'http://127\.0\.0\.1:\d+/auth/connect/\S+')
if (-not $m.Success) { Write-Host $pair; Write-Host 'Could not get a sign-in link.' -ForegroundColor Red; exit 1 }
Write-Host ('Opening {0}' -f $m.Value) -ForegroundColor Green
Write-Host 'The agent can read/write files and run commands as you. Review what it plans before you approve.' -ForegroundColor Yellow
Start-Process $m.Value
