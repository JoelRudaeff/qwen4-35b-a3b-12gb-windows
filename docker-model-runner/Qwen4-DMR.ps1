<#
.SYNOPSIS
    Tune and run Qwen4-35B-A3B in Docker Model Runner on a 12 GB NVIDIA GPU (RTX 4070 Ti).

.DESCRIPTION
    Docker Desktop 4.89 ships Docker Model Runner (DMR) v1.2.8 with llama.cpp b9879, which
    cannot load Qwen4 ("unknown model architecture: 'qwen4exp'"). DMR also always passes
    -ngl 999, so a 35B MoE that does not fit in 12 GB needs --n-cpu-moe to keep part of the
    expert weights in system RAM. This script fixes both through DMR's local API
    (http://localhost:12434):

      Tune    Switch DMR to a Qwen4-capable llama.cpp CUDA build, then load and benchmark
              the model with different GPU/CPU splits (plus MTP and batch-size options),
              save the fastest config that still leaves VRAM headroom, and apply it.
              Takes roughly 10-25 minutes. Run it once (and again after driver/Docker updates).
      Start   Use after every reboot / Docker Desktop restart: starts Docker Desktop if it
              is not running, re-installs the llama.cpp build if DMR reverted it, applies
              the saved config and preloads the model.
      Status  Show backend version, loaded model, active config and VRAM use.
      Reset   Remove this script's config from DMR (back to Docker defaults), remove the
              startup shortcut and the LLAMA_SERVER_VERSION variable if this script set them.

.NOTES
    Needs Docker Desktop > Settings > AI: "Enable Docker Model Runner",
    "Enable host-side TCP support" (port 12434) and "Enable GPU-backed inference".

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\Qwen4-DMR.ps1 -Mode Tune
.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\Qwen4-DMR.ps1 -Mode Tune -ContextSize 131072
.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\Qwen4-DMR.ps1 -Mode Start -InstallStartupShortcut
#>
[CmdletBinding()]
param(
    [ValidateSet('Tune', 'Start', 'Status', 'Reset')]
    [string]$Mode = 'Start',

    # Model reference as Docker Model Runner knows it.
    [string]$Model = 'ai/qwen4:35b-a3b',

    # Context window in tokens. 65536 is a good balance on 12 GB; 131072 costs ~0.7 GB more VRAM.
    [int]$ContextSize = 65536,

    # llama.cpp builds to try, in order (tags of Docker's docker-model-backend-llamacpp image).
    [string[]]$LlamaCppVersions = @('v1.2.0', 'latest', 'v1.1.1'),

    [string]$ApiBase = 'http://localhost:12434',

    # VRAM (MiB) to keep free for Windows, the browser, etc. after the model is loaded.
    [int]$VramMarginMiB = 500,

    # How long DMR keeps the model loaded while idle: "30m", "2h", "-1" = until Docker stops.
    [string]$KeepAlive = '30m',

    # Optional server-wide default thinking level: low, high or xhigh. Empty = model default (high).
    [string]$ReasoningEffort = '',

    # Highest --n-cpu-moe the tuner starts from (the model has 40 layers).
    [ValidateRange(0, 40)]
    [int]$StartCpuMoe = 32,

    [switch]$SkipMtp,
    [switch]$SkipUbatch,

    # Also set the LLAMA_SERVER_VERSION user environment variable so DMR keeps the chosen
    # llama.cpp build across Docker Desktop restarts (only works if DMR honors it; the
    # Start mode re-installs the build anyway when needed).
    [switch]$PinVersion,

    # Create a shortcut in the Startup folder that runs "-Mode Start" at every logon.
    [switch]$InstallStartupShortcut,

    # Wait this many minutes for you to enable GPU-backed inference before giving up.
    [int]$GpuWaitMinutes = 15,

    [string]$ConfigPath = ''
)

$ErrorActionPreference = 'Stop'
if ($ReasoningEffort -and (@('low', 'high', 'xhigh') -notcontains $ReasoningEffort)) {
    Write-Host "-ReasoningEffort must be low, high or xhigh (or left empty)." -ForegroundColor Red
    exit 2
}
$script:IsWin =([System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT)
$script:Here = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
if (-not $ConfigPath) { $ConfigPath = Join-Path $script:Here 'qwen4-config.json' }
$script:ResultsPath = Join-Path $script:Here 'tuning-results.md'
$script:LogPath = Join-Path $script:Here 'qwen4-dmr.log'
$script:Results = New-Object System.Collections.ArrayList
$script:BestVersion = $null

$script:Bound = $PSBoundParameters

Add-Type -AssemblyName System.Net.Http
$handler = New-Object System.Net.Http.HttpClientHandler
$handler.UseProxy = $false          # never send localhost traffic through a system proxy
$script:Http = New-Object System.Net.Http.HttpClient -ArgumentList $handler
$script:Http.Timeout = [System.Threading.Timeout]::InfiniteTimeSpan

# ----------------------------------------------------------------------------- output

function Write-Log {
    param([string]$Message, [string]$Color = 'Gray', [switch]$NoConsole)
    $line = '[{0}] {1}' -f (Get-Date -Format 'HH:mm:ss'), $Message
    if (-not $NoConsole) { Write-Host $line -ForegroundColor $Color }
    try { Add-Content -Path $script:LogPath -Value $line -Encoding UTF8 } catch { }
}
function Write-Step([string]$m) { Write-Log ('== ' + $m) 'Cyan' }
function Write-Ok([string]$m) { Write-Log $m 'Green' }
function Write-Warn2([string]$m) { Write-Log ('WARNING: ' + $m) 'Yellow' }
function Write-Fail([string]$m) { Write-Log ('ERROR: ' + $m) 'Red' }

function Get-Prop {
    param($Object, [string]$Name)
    if ($null -eq $Object) { return $null }
    $p = $Object.PSObject.Properties[$Name]
    if ($null -eq $p) { return $null }
    return $p.Value
}

# ----------------------------------------------------------------------------- DMR API

function Invoke-Dmr {
    param(
        [string]$Method = 'GET',
        [string]$Path,
        $Body = $null,
        [int]$TimeoutSec = 60,
        [int]$Attempts = 3
    )
    $uri = $ApiBase.TrimEnd('/') + $Path
    $json = $null
    if ($null -ne $Body) {
        if ($Body -is [string]) { $json = $Body } else { $json = ConvertTo-Json -InputObject $Body -Depth 10 -Compress }
    }
    $result = $null
    for ($attempt = 1; $attempt -le $Attempts; $attempt++) {
        $req = New-Object System.Net.Http.HttpRequestMessage -ArgumentList (New-Object System.Net.Http.HttpMethod -ArgumentList $Method), $uri
        if ($null -ne $json) {
            $req.Content = New-Object System.Net.Http.StringContent -ArgumentList $json, ([System.Text.Encoding]::UTF8), 'application/json'
        }
        $cts = New-Object System.Threading.CancellationTokenSource -ArgumentList ([TimeSpan]::FromSeconds($TimeoutSec))
        try {
            $resp = $script:Http.SendAsync($req, $cts.Token).GetAwaiter().GetResult()
            $text = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
            $obj = $null
            if ($text) { try { $obj = ConvertFrom-Json -InputObject $text } catch { $obj = $null } }
            return [pscustomobject]@{ Ok = [bool]$resp.IsSuccessStatusCode; Status = [int]$resp.StatusCode; Text = [string]$text; Json = $obj }
        }
        catch {
            $msg = $_.Exception.GetBaseException().Message
            $timedOut = $cts.IsCancellationRequested
            if ($timedOut) { $msg = "timed out after $TimeoutSec s ($msg)" }
            $result = [pscustomobject]@{ Ok = $false; Status = 0; Text = [string]$msg; Json = $null }
            if ($timedOut) { return $result }
            # Transport-level failure (connection reset/closed): retry after a short pause.
            if ($attempt -lt $Attempts) { Start-Sleep -Seconds (2 * $attempt) }
        }
        finally {
            $cts.Dispose()
            $req.Dispose()
        }
    }
    return $result
}

function Wait-DmrApi {
    param([int]$TimeoutSec = 300)
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    $warned = $false
    while ((Get-Date) -lt $deadline) {
        $r = Invoke-Dmr -Path '/engines/status' -TimeoutSec 10 -Attempts 1
        if ($r.Ok) { return $true }
        if (-not $warned) {
            Write-Log "Waiting for Docker Model Runner at $ApiBase ..." 'DarkGray'
            $warned = $true
        }
        Start-Sleep -Seconds 5
    }
    return $false
}

function Get-LlamaStatus {
    $r = Invoke-Dmr -Path '/engines/status' -TimeoutSec 15
    $raw = [string](Get-Prop $r.Json 'llama.cpp')
    $st = [pscustomobject]@{ Raw = $raw; State = ''; Tag = ''; Version = ''; Variant = '' }
    if ($raw -match '^\s*([A-Za-z ]+?)\s*:') { $st.State = $Matches[1] }
    if ($raw -match 'llama\.cpp\s+(\S+)') {
        $st.Tag = $Matches[1]
        if ($st.Tag -match '^(.+)-(cpu|cuda|vulkan|rocm|opencl|metal|musa|sycl)$') {
            $st.Version = $Matches[1]
            $st.Variant = $Matches[2]
        }
    }
    return $st
}

function Get-EngineLogTail {
    param([int]$Lines = 400, [string]$Pattern = '')
    if (-not $env:LOCALAPPDATA) { return @() }
    $p = Join-Path $env:LOCALAPPDATA 'Docker\log\host\inference-llama.cpp-server.log'
    if (-not (Test-Path $p)) { return @() }
    try {
        $tail = Get-Content -Path $p -Tail $Lines -ErrorAction Stop
        if ($Pattern) { $tail = @($tail | Where-Object { $_ -match $Pattern }) }
        return @($tail)
    }
    catch { return @() }
}

# ----------------------------------------------------------------------------- GPU

function Find-NvidiaSmi {
    $c = Get-Command 'nvidia-smi' -ErrorAction SilentlyContinue
    if ($c) { return $c.Source }
    $cands = @()
    if ($env:SystemRoot) { $cands += (Join-Path $env:SystemRoot 'System32\nvidia-smi.exe') }
    if ($env:ProgramFiles) { $cands += (Join-Path $env:ProgramFiles 'NVIDIA Corporation\NVSMI\nvidia-smi.exe') }
    foreach ($x in $cands) { if (Test-Path $x) { return $x } }
    return $null
}

function Get-GpuInfo {
    $smi = Find-NvidiaSmi
    if (-not $smi) { return $null }
    try {
        $out = & $smi '--query-gpu=name,driver_version,memory.used,memory.total' '--format=csv,noheader,nounits' 2>$null
        $line = @($out | Where-Object { $_ -and $_.Trim() })[0]
        if (-not $line) { return $null }
        $f = $line.Split(',') | ForEach-Object { $_.Trim() }
        return [pscustomobject]@{ Name = $f[0]; Driver = $f[1]; UsedMiB = [int]$f[2]; TotalMiB = [int]$f[3] }
    }
    catch { return $null }
}

# ----------------------------------------------------------------------------- backend

function Wait-CudaBackend {
    param([int]$WaitMinutes)
    $st = Get-LlamaStatus
    if ($st.Variant -eq 'cuda' -and $st.State -eq 'Running') { return $st }
    if ($st.State -eq 'Error') {
        Write-Log ('Docker Model Runner reports an error, will repair it: ' + $st.Raw) 'DarkGray'
        return $st
    }
    if ($st.Variant -eq 'cuda' -or $st.State -eq 'Installing') {
        Write-Log ('Docker Model Runner is still preparing llama.cpp: ' + $st.Raw) 'DarkGray'
    }
    else {
        Write-Warn2 ("Docker Model Runner is using a CPU-only llama.cpp build ({0})." -f $st.Raw)
        Write-Host ''
        Write-Host '  Turn on GPU inference:' -ForegroundColor Yellow
        Write-Host '    Docker Desktop > Settings (gear icon) > AI > tick "Enable GPU-backed inference" > Apply' -ForegroundColor Yellow
        Write-Host '    (if it is not under AI, look under Settings > Beta features)' -ForegroundColor Yellow
        Write-Host ''
    }
    if ($WaitMinutes -le 0) { return $null }
    Write-Log "Waiting up to $WaitMinutes min for the CUDA build to appear (Docker downloads it after you click Apply)..." 'DarkGray'
    $deadline = (Get-Date).AddMinutes($WaitMinutes)
    $last = ''
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 10
        if (-not (Wait-DmrApi -TimeoutSec 120)) { continue }
        $st = Get-LlamaStatus
        if ($st.Raw -ne $last) { Write-Log ('  status: ' + $st.Raw) 'DarkGray'; $last = $st.Raw }
        if ($st.Variant -eq 'cuda' -and $st.State -eq 'Running') { Write-Ok 'GPU (CUDA) build is active.'; return $st }
    }
    return $null
}

function Restore-GpuHelper {
    # Docker Model Runner v1.2.8 wipes ~/.docker/bin/inference on every llama.cpp download,
    # including com.docker.nv-gpu-info.exe, which it needs for the CUDA check before the next
    # install. Docker Desktop ships the original in resources\model-runner\bin; copy it back.
    if (-not $script:IsWin -or -not $env:USERPROFILE) { return }
    $dir = Join-Path $env:USERPROFILE '.docker\bin\inference'
    $dst = Join-Path $dir 'com.docker.nv-gpu-info.exe'
    if (Test-Path $dst) { return }
    $cands = @()
    if ($env:LOCALAPPDATA) { $cands += (Join-Path $env:LOCALAPPDATA 'Programs\DockerDesktop\resources\model-runner\bin\com.docker.nv-gpu-info.exe') }
    if ($env:ProgramFiles) { $cands += (Join-Path $env:ProgramFiles 'Docker\Docker\resources\model-runner\bin\com.docker.nv-gpu-info.exe') }
    foreach ($c in $cands) {
        if (Test-Path $c) {
            try {
                if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
                Copy-Item -Path $c -Destination $dst -Force
                Write-Log ("Restored Docker's GPU-check helper from {0}" -f $c) 'DarkGray'
            }
            catch { Write-Warn2 ("Could not restore com.docker.nv-gpu-info.exe: {0}" -f $_.Exception.Message) }
            return
        }
    }
    Write-Warn2 'com.docker.nv-gpu-info.exe was not found in the Docker Desktop folder; the CUDA build may fail to install.'
}

function Install-LlamaCppBuild {
    param([string[]]$Versions)
    $st = Get-LlamaStatus
    if ($st.State -eq 'Running' -and $st.Variant -eq 'cuda' -and ($Versions -contains $st.Version)) {
        Write-Ok ("llama.cpp {0} (CUDA) is already active." -f $st.Version)
        return $st.Version
    }
    foreach ($v in $Versions) {
        Write-Step ("Switching Docker Model Runner to llama.cpp {0} (CUDA). The download can take a few minutes..." -f $v)
        $u = Invoke-Dmr -Method POST -Path '/engines/uninstall-backend' -Body @{ backend = 'llama.cpp' } -TimeoutSec 120
        if (-not $u.Ok) { Write-Warn2 ("uninstall-backend returned {0}: {1}" -f $u.Status, $u.Text.Trim()) }
        Restore-GpuHelper
        $i = Invoke-Dmr -Method POST -Path '/engines/install-backend' -Body ([ordered]@{ backend = 'llama.cpp'; version = $v }) -TimeoutSec 2700
        if (-not $i.Ok) {
            Write-Warn2 ("install-backend {0} returned {1}: {2}" -f $v, $i.Status, $i.Text.Trim())
            continue
        }
        # install-backend answers 200 even when the download failed, so check the status.
        $deadline = (Get-Date).AddMinutes(10)
        $st = Get-LlamaStatus
        while ($st.State -ne 'Running' -and $st.State -ne 'Error' -and (Get-Date) -lt $deadline) {
            Start-Sleep -Seconds 3
            $st = Get-LlamaStatus
        }
        if ($st.State -eq 'Running' -and $st.Version -eq $v -and $st.Variant -eq 'cuda') {
            Write-Ok ("Now running: {0}" -f $st.Raw)
            return $v
        }
        Write-Warn2 ("llama.cpp {0} did not install: {1}" -f $v, $st.Raw)
    }
    return $null
}

# ----------------------------------------------------------------------------- model config

function Remove-ModelFromMemory {
    $r = Invoke-Dmr -Method POST -Path '/engines/unload' -Body ([ordered]@{ all = $false; backend = 'llama.cpp'; models = @($Model) }) -TimeoutSec 120
    Start-Sleep -Seconds 2
    return $r
}

function Set-ModelConfig {
    param([int]$Context, [string[]]$Flags, [string]$Keep = '')
    $body = [ordered]@{ model = $Model }
    if ($Context -gt 0) { $body['context-size'] = $Context }
    if ($Flags -and $Flags.Count -gt 0) { $body['runtime-flags'] = @($Flags | ForEach-Object { [string]$_ }) }
    if ($Keep) { $body['keep_alive'] = $Keep }
    for ($attempt = 1; $attempt -le 4; $attempt++) {
        [void](Remove-ModelFromMemory)
        $r = Invoke-Dmr -Method POST -Path '/engines/_configure' -Body $body -TimeoutSec 60
        if ($r.Ok) { return $r }
        if ($r.Status -eq 409) { Start-Sleep -Seconds (3 * $attempt); continue }
        throw ("configure failed ({0}): {1}" -f $r.Status, $r.Text.Trim())
    }
    throw 'configure failed: the model stayed loaded (409 conflict). Close apps that are using it and retry.'
}

function New-RuntimeFlags {
    param([int]$NCpuMoe, [string]$Kv = 'q8_0', [int]$Ubatch = 0, [int]$Mtp = 0)
    $f = New-Object System.Collections.Generic.List[string]
    # -ngl 999 is always added by Docker Model Runner; keep the first N layers' experts in RAM.
    foreach ($x in @('--fit', 'off', '-np', '1', '--no-mmproj-offload', '--n-cpu-moe', [string]$NCpuMoe)) { $f.Add($x) }
    if ($Kv -and $Kv -ne 'f16') { foreach ($x in @('-ctk', $Kv, '-ctv', $Kv)) { $f.Add($x) } }
    if ($Ubatch -gt 0) { foreach ($x in @('-b', [string]([Math]::Max(2048, $Ubatch)), '-ub', [string]$Ubatch)) { $f.Add($x) } }
    if ($Mtp -gt 0) { foreach ($x in @('--spec-type', 'draft-mtp', '--spec-draft-n-max', [string]$Mtp)) { $f.Add($x) } }
    # Qwen's recommended sampling for thinking mode (clients can still override per request).
    foreach ($x in @('--temp', '1.0', '--top-p', '0.95', '--top-k', '20', '--min-p', '0')) { $f.Add($x) }
    if ($ReasoningEffort) { $f.Add('--chat-template-kwargs'); $f.Add('{"reasoning_effort":"' + $ReasoningEffort + '"}') }
    return , $f.ToArray()
}

# ----------------------------------------------------------------------------- benchmark

function New-BenchPrompt {
    $svc = @('ingest', 'billing', 'search', 'auth', 'render', 'scheduler', 'cache', 'export', 'audit', 'notify')
    $res = @('Postgres', 'Redis', 'S3', 'Kafka', 'SQLite', 'NATS', 'MinIO', 'Elastic', 'etcd', 'RabbitMQ')
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('Below are design notes for an internal platform. Read them carefully.')
    for ($i = 0; $i -lt 24; $i++) {
        $a = $svc[$i % 10]; $b = $res[($i * 3) % 10]; $c = $res[($i * 7 + 1) % 10]
        $fmt = "Section {0}: The {1} service stores its primary state in {2} and publishes change events to {3}. " +
        "Requests are authenticated at the gateway, rate limited per tenant, and retried with exponential backoff " +
        "starting at {4} ms. Batch jobs run every {5} minutes, compact old records, and emit metrics for latency, " +
        "error ratio and queue depth. On failure the service degrades to read-only mode, alerts the on-call engineer, " +
        "and replays missed events once {2} is healthy again. Capacity planning assumes {6} requests per second at peak " +
        "with a p99 latency budget of {7} ms."
        $line = $fmt -f ($i + 1), $a, $b, $c, (50 + 10 * $i), (5 + $i), (800 + 150 * $i), (120 + 5 * $i)
        [void]$sb.AppendLine($line)
    }
    [void]$sb.AppendLine('Write a detailed technical review of this platform: risks, bottlenecks and concrete improvements for each service.')
    return $sb.ToString()
}
$script:BenchPrompt = New-BenchPrompt

function Invoke-Benchmark {
    param([int]$MaxTokens = 192, [int]$TimeoutSec = 300)
    $body = [ordered]@{
        model        = $Model
        messages     = @(@{ role = 'user'; content = $script:BenchPrompt })
        max_tokens   = $MaxTokens
        temperature  = 1.0
        top_p        = 0.95
        top_k        = 20
        min_p        = 0
        seed         = 42
        ignore_eos   = $true
        cache_prompt = $false
        stream       = $false
    }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $r = Invoke-Dmr -Method POST -Path '/engines/v1/chat/completions' -Body $body -TimeoutSec $TimeoutSec
    $sw.Stop()
    $out = [pscustomobject]@{ Ok = $false; PP = 0.0; TG = 0.0; PromptN = 0; GenN = 0; DraftN = 0; DraftOk = 0; WallSec = [Math]::Round($sw.Elapsed.TotalSeconds, 1); Error = ''; Text = '' }
    if (-not $r.Ok) {
        $err = $r.Text
        $e = Get-Prop $r.Json 'error'
        if ($e) { $m = Get-Prop $e 'message'; if ($m) { $err = $m } else { $err = [string]$e } }
        $out.Error = ("HTTP {0}: {1}" -f $r.Status, ([string]$err).Trim())
        return $out
    }
    $t = Get-Prop $r.Json 'timings'
    $u = Get-Prop $r.Json 'usage'
    if ($t) {
        $out.PP = [double](Get-Prop $t 'prompt_per_second')
        $out.TG = [double](Get-Prop $t 'predicted_per_second')
        $out.PromptN = [int](Get-Prop $t 'prompt_n')
        $out.GenN = [int](Get-Prop $t 'predicted_n')
        $dn = Get-Prop $t 'draft_n'; if ($dn) { $out.DraftN = [int]$dn }
        $da = Get-Prop $t 'draft_n_accepted'; if ($da) { $out.DraftOk = [int]$da }
    }
    elseif ($u) {
        $out.GenN = [int](Get-Prop $u 'completion_tokens')
        $out.PromptN = [int](Get-Prop $u 'prompt_tokens')
        if ($sw.Elapsed.TotalSeconds -gt 0) { $out.TG = $out.GenN / $sw.Elapsed.TotalSeconds }
    }
    $ch = @(Get-Prop $r.Json 'choices')
    if ($ch.Count -gt 0) {
        $msg = Get-Prop $ch[0] 'message'
        $txt = [string](Get-Prop $msg 'content')
        if (-not $txt) { $txt = [string](Get-Prop $msg 'reasoning_content') }
        $out.Text = $txt
    }
    $out.Ok = ($out.TG -gt 0)
    if (-not $out.Ok) { $out.Error = 'no timing data in the response' }
    return $out
}

function Get-Score {
    param($R)
    # Time for a typical turn: 4000 prompt tokens + 800 generated tokens (thinking is verbose).
    if (-not $R.Ok -or $R.TG -le 0) { return 0.0 }
    $pp = $R.PP
    if ($pp -le 0) { $pp = 500 }
    $t = 4000.0 / $pp + 800.0 / $R.TG
    return [Math]::Round(1000.0 / $t, 2)
}

function Test-Candidate {
    param([int]$NCpuMoe, [string]$Kv = 'q8_0', [int]$Ubatch = 0, [int]$Mtp = 0)
    $label = "n-cpu-moe=$NCpuMoe kv=$Kv"
    if ($Ubatch -gt 0) { $label += " ubatch=$Ubatch" }
    if ($Mtp -gt 0) { $label += " mtp=$Mtp" }
    Write-Step ("Testing {0}" -f $label)
    $flags = New-RuntimeFlags -NCpuMoe $NCpuMoe -Kv $Kv -Ubatch $Ubatch -Mtp $Mtp
    $res = [pscustomobject]@{
        Id = $script:Results.Count; Label = $label; NCpuMoe = $NCpuMoe; Kv = $Kv; Ubatch = $Ubatch; Mtp = $Mtp; Flags = $flags
        Ok = $false; Eligible = $false; PP = 0.0; TG = 0.0; LoadSec = 0.0; DraftRate = $null
        VramUsed = 0; VramTotal = 0; VramFree = 0; Score = 0.0; Error = ''
    }
    try { [void](Set-ModelConfig -Context $ContextSize -Flags $flags) }
    catch { $res.Error = $_.Exception.Message; Write-Fail $res.Error; [void]$script:Results.Add($res); return $res }

    $warm = Invoke-Benchmark -MaxTokens 32 -TimeoutSec 1500
    $res.LoadSec = $warm.WallSec
    if (-not $warm.Ok) {
        $res.Error = $warm.Error
        $hint = Get-EngineLogTail -Lines 300 -Pattern '( E |error|failed|out of memory|unknown model|CUDA error)'
        if ($hint.Count -gt 0) { $res.Error += ' | log: ' + (($hint | Select-Object -Last 3) -join ' / ') }
        Write-Fail ("  load/warm-up failed: {0}" -f $res.Error)
        [void]$script:Results.Add($res)
        return $res
    }
    $b = Invoke-Benchmark -MaxTokens 192 -TimeoutSec 900
    if (-not $b.Ok) { $b = Invoke-Benchmark -MaxTokens 192 -TimeoutSec 900 }
    if (-not $b.Ok) {
        $res.Error = $b.Error
        Write-Fail ("  benchmark failed: {0}" -f $res.Error)
        [void]$script:Results.Add($res)
        return $res
    }
    $res.Ok = $true
    $res.PP = [Math]::Round($b.PP, 1)
    $res.TG = [Math]::Round($b.TG, 2)
    if ($b.DraftN -gt 0) { $res.DraftRate = [Math]::Round($b.DraftOk / [double]$b.DraftN, 2) }
    $gpu = Get-GpuInfo
    if ($gpu) {
        $res.VramUsed = $gpu.UsedMiB
        $res.VramTotal = $gpu.TotalMiB
        $res.VramFree = $gpu.TotalMiB - $gpu.UsedMiB
    }
    else {
        $res.VramFree = $VramMarginMiB   # unknown: treat as just enough
    }
    $res.Score = Get-Score $res
    $res.Eligible = ($res.Ok -and $res.VramFree -ge $VramMarginMiB)
    $msg = "  prompt {0} tok/s | generation {1} tok/s | VRAM {2}/{3} MiB (free {4}) | load {5}s" -f $res.PP, $res.TG, $res.VramUsed, $res.VramTotal, $res.VramFree, $res.LoadSec
    if ($null -ne $res.DraftRate) { $msg += (" | MTP acceptance {0}" -f $res.DraftRate) }
    if ($res.Eligible) { Write-Ok $msg } else { Write-Warn2 ($msg + ' -> not enough VRAM headroom') }
    [void]$script:Results.Add($res)
    return $res
}

function Get-Best {
    $e = @($script:Results | Where-Object { $_.Eligible })
    if ($e.Count -eq 0) { return $null }
    return ($e | Sort-Object -Property Score -Descending | Select-Object -First 1)
}

# ----------------------------------------------------------------------------- config file

function Save-TunedConfig {
    param($Best, [string]$Version, $Gpu)
    $cfg = [ordered]@{
        model           = $Model
        contextSize     = $ContextSize
        llamaCppVersion = $Version
        runtimeFlags    = @($Best.Flags)
        keepAlive       = $KeepAlive
        tunedAt         = (Get-Date).ToString('s')
        gpu             = $(if ($Gpu) { $Gpu.Name } else { '' })
        driver          = $(if ($Gpu) { $Gpu.Driver } else { '' })
        result          = [ordered]@{
            label          = $Best.Label
            promptTokPerS  = $Best.PP
            genTokPerS     = $Best.TG
            vramUsedMiB    = $Best.VramUsed
            vramTotalMiB   = $Best.VramTotal
        }
    }
    $json = ConvertTo-Json -InputObject $cfg -Depth 10
    [System.IO.File]::WriteAllText($ConfigPath, $json, (New-Object System.Text.UTF8Encoding -ArgumentList $false))
    Write-Ok ("Saved config to {0}" -f $ConfigPath)
}

function Read-TunedConfig {
    if (-not (Test-Path $ConfigPath)) { return $null }
    try { return (Get-Content -Path $ConfigPath -Raw | ConvertFrom-Json) } catch { return $null }
}

function Write-ResultsFile {
    param($Best, [string]$Version, $Gpu, $BaselineUsed)
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('# Qwen4-35B-A3B tuning results')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine(('- Date: {0}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm')))
    [void]$sb.AppendLine(('- Model: {0}, context {1} tokens' -f $Model, $ContextSize))
    [void]$sb.AppendLine(('- llama.cpp: {0} (CUDA) via Docker Model Runner' -f $Version))
    if ($Gpu) { [void]$sb.AppendLine(('- GPU: {0}, driver {1}, {2} MiB; {3} MiB in use before loading' -f $Gpu.Name, $Gpu.Driver, $Gpu.TotalMiB, $BaselineUsed)) }
    [void]$sb.AppendLine(('- VRAM headroom required: {0} MiB' -f $VramMarginMiB))
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('| Config | Prompt tok/s | Gen tok/s | VRAM used MiB | Free MiB | Score | Note |')
    [void]$sb.AppendLine('|---|---:|---:|---:|---:|---:|---|')
    foreach ($r in $script:Results) {
        $note = ''
        if (-not $r.Ok) { $note = 'failed: ' + ($r.Error -replace '\|', '/') }
        elseif (-not $r.Eligible) { $note = 'too little VRAM headroom' }
        if ($Best -and $r.Id -eq $Best.Id) { $note = 'CHOSEN' }
        if ($null -ne $r.DraftRate) { $note = ($note + ' MTP acceptance ' + $r.DraftRate).Trim() }
        if ($note.Length -gt 140) { $note = $note.Substring(0, 140) + '...' }
        [void]$sb.AppendLine(('| {0} | {1} | {2} | {3} | {4} | {5} | {6} |' -f $r.Label, $r.PP, $r.TG, $r.VramUsed, $r.VramFree, $r.Score, $note))
    }
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('Score = 1000 / (seconds for a 4000-token prompt + 800 generated tokens). Higher is better.')
    if ($Best) {
        [void]$sb.AppendLine('')
        [void]$sb.AppendLine('Chosen runtime flags:')
        [void]$sb.AppendLine('')
        [void]$sb.AppendLine('```')
        [void]$sb.AppendLine(($Best.Flags -join ' '))
        [void]$sb.AppendLine('```')
    }
    [System.IO.File]::WriteAllText($script:ResultsPath, $sb.ToString(), (New-Object System.Text.UTF8Encoding -ArgumentList $false))
    Write-Ok ("Wrote {0}" -f $script:ResultsPath)
}

# ----------------------------------------------------------------------------- helpers

function Start-DockerDesktopIfNeeded {
    if (-not $script:IsWin) { return }
    $running = Get-Process -Name 'Docker Desktop' -ErrorAction SilentlyContinue
    if ($running) { return }
    $cands = @()
    if ($env:LOCALAPPDATA) { $cands += (Join-Path $env:LOCALAPPDATA 'Programs\DockerDesktop\Docker Desktop.exe') }
    if ($env:ProgramFiles) { $cands += (Join-Path $env:ProgramFiles 'Docker\Docker\Docker Desktop.exe') }
    foreach ($exe in $cands) {
        if (Test-Path $exe) {
            Write-Log "Starting Docker Desktop ($exe)..." 'DarkGray'
            Start-Process -FilePath $exe | Out-Null
            return
        }
    }
    Write-Warn2 'Docker Desktop is not running and was not found in the usual install folders. Start it manually.'
}

function Install-StartupShortcutFile {
    if (-not $script:IsWin) { return }
    $startup = [Environment]::GetFolderPath('Startup')
    $lnk = Join-Path $startup 'Qwen4 - Docker Model Runner.lnk'
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $sh = New-Object -ComObject WScript.Shell
    $s = $sh.CreateShortcut($lnk)
    $s.TargetPath = $ps
    $s.Arguments = ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Minimized -File "{0}" -Mode Start' -f $PSCommandPath)
    $s.WorkingDirectory = $script:Here
    $s.WindowStyle = 7
    $s.Description = 'Start Docker Desktop and load Qwen4 with the tuned settings'
    $s.Save()
    Write-Ok ("Startup shortcut created: {0}" -f $lnk)
}

# Reset removes LLAMA_SERVER_VERSION only if this script set it: the value it wrote is recorded here.
$script:PinMarker = $(if ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA 'qwen4\dmr-pinned-version.txt' } else { Join-Path $script:Here 'dmr-pinned-version.txt' })

function Set-PinnedVersion([string]$Version) {
    if (-not $script:IsWin -or -not $Version) { return }
    $before = [Environment]::GetEnvironmentVariable('LLAMA_SERVER_VERSION', 'User')
    # if the user had set it themselves (and there is no marker from an earlier run), leave it alone
    if ($before -and $before -ne $Version -and -not (Test-Path $script:PinMarker)) {
        Write-Warn2 ("LLAMA_SERVER_VERSION is already set to {0} (not by this script); leaving it as it is." -f $before)
        return
    }
    [Environment]::SetEnvironmentVariable('LLAMA_SERVER_VERSION', $Version, 'User')
    $dir = Split-Path -Parent $script:PinMarker
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    [System.IO.File]::WriteAllText($script:PinMarker, $Version, (New-Object System.Text.UTF8Encoding -ArgumentList $false))
    Write-Ok ("Set user environment variable LLAMA_SERVER_VERSION={0} (takes effect when Docker Desktop restarts)." -f $Version)
}

function Show-Status {
    if (-not (Wait-DmrApi -TimeoutSec 15)) {
        Write-Fail "Docker Model Runner is not reachable at $ApiBase (is Docker Desktop running, with host-side TCP support on port 12434?)."
        return
    }
    $st = Get-LlamaStatus
    Write-Host ('Backend : ' + $st.Raw)
    $ps = Invoke-Dmr -Path '/engines/ps'
    Write-Host ('Loaded  : ' + $ps.Text.Trim())
    $cf = Invoke-Dmr -Path ('/engines/_configure?model=' + [uri]::EscapeDataString($Model))
    Write-Host ('Config  : ' + $cf.Text.Trim())
    $gpu = Get-GpuInfo
    if ($gpu) { Write-Host ('GPU     : {0} (driver {1}) {2}/{3} MiB used' -f $gpu.Name, $gpu.Driver, $gpu.UsedMiB, $gpu.TotalMiB) }
    $cfg = Read-TunedConfig
    if ($cfg) { Write-Host ('Saved   : {0} | llama.cpp {1} | ctx {2} | {3}' -f $cfg.tunedAt, $cfg.llamaCppVersion, $cfg.contextSize, ($cfg.runtimeFlags -join ' ')) }
}

# ----------------------------------------------------------------------------- modes

function Invoke-Tune {
    Write-Step 'Checking Docker Model Runner'
    if (-not (Wait-DmrApi -TimeoutSec 120)) {
        Write-Fail "Docker Model Runner is not reachable at $ApiBase. In Docker Desktop > Settings > AI enable 'Docker Model Runner' and 'host-side TCP support' (port 12434)."
        return 1
    }
    $gpu = Get-GpuInfo
    if ($gpu) {
        Write-Log ('GPU: {0}, driver {1}, {2}/{3} MiB used' -f $gpu.Name, $gpu.Driver, $gpu.UsedMiB, $gpu.TotalMiB)
        $major = 0
        [void][int]::TryParse(($gpu.Driver -split '\.')[0], [ref]$major)
        if ($major -gt 0 -and $major -lt 580) { Write-Warn2 'NVIDIA driver is older than 580. If the CUDA build fails to start, update the driver.' }
    }
    else { Write-Warn2 'nvidia-smi not found: VRAM headroom cannot be measured, results will rely on speed only.' }

    $st = Wait-CudaBackend -WaitMinutes $GpuWaitMinutes
    if (-not $st) { Write-Fail 'GPU-backed inference is still off. Enable it and run this again.'; return 1 }

    $version = Install-LlamaCppBuild -Versions $LlamaCppVersions
    if (-not $version) {
        Write-Fail ('Could not install any of these llama.cpp builds: {0}. Check your internet connection or update Docker Desktop.' -f ($LlamaCppVersions -join ', '))
        return 1
    }
    $script:BestVersion = $version
    if ($PinVersion) { Set-PinnedVersion $version }

    Write-Step 'Measuring idle VRAM'
    [void](Invoke-Dmr -Method POST -Path '/engines/unload' -Body ([ordered]@{ all = $true }) -TimeoutSec 120)
    Start-Sleep -Seconds 3
    $base = Get-GpuInfo
    $baselineUsed = 0
    if ($base) { $baselineUsed = $base.UsedMiB; Write-Log ('VRAM in use by Windows/apps before loading: {0} MiB of {1} MiB' -f $base.UsedMiB, $base.TotalMiB) }
    Write-Log 'Tip: close games/browsers with heavy GPU use while tuning, so the result reflects your normal desktop.' 'DarkGray'

    # 1) First load: a safe split. Falls back to an f16 KV cache if q8_0 is not supported.
    $kv = 'q8_0'
    $n = $StartCpuMoe
    $r = Test-Candidate -NCpuMoe $n -Kv $kv
    if (-not $r.Ok) {
        if ($r.Error -match 'unknown model architecture') {
            Write-Fail ("llama.cpp {0} still cannot load Qwen4. Try: -LlamaCppVersions latest" -f $version)
            return 1
        }
        $kv = 'f16'
        $n = [Math]::Min(40, $StartCpuMoe + 2)
        $r = Test-Candidate -NCpuMoe $n -Kv $kv
        if (-not $r.Ok) {
            Write-Fail 'The model does not load even with a conservative split. See the error above and qwen4-dmr.log.'
            Write-ResultsFile -Best $null -Version $version -Gpu $base -BaselineUsed $baselineUsed
            return 1
        }
    }
    while (-not $r.Eligible -and $n -lt 40) {
        $n = [Math]::Min(40, $n + 4)
        $r = Test-Candidate -NCpuMoe $n -Kv $kv
    }
    if (-not $r.Eligible) { Write-Fail 'Even with all experts in RAM there is not enough VRAM headroom. Lower -ContextSize or -VramMarginMiB.'; return 1 }

    # 2) Move expert layers onto the GPU in steps of 3 until VRAM runs out or speed drops
    #    (Windows silently spills to shared memory instead of failing, so speed is checked too).
    $bestTg = $r.TG
    $lastGood = $n
    $firstBad = -1
    $n = $n - 3
    while ($n -ge 0) {
        $r = Test-Candidate -NCpuMoe $n -Kv $kv
        if (-not $r.Eligible -or $r.TG -lt 0.93 * $bestTg) { $firstBad = $n; break }
        $lastGood = $n
        if ($r.TG -gt $bestTg) { $bestTg = $r.TG }
        $n = $n - 3
    }
    # 3) Refine one layer at a time between the last good and the first bad split.
    if ($firstBad -ge 0) {
        for ($m = $lastGood - 1; $m -gt $firstBad; $m--) {
            $r = Test-Candidate -NCpuMoe $m -Kv $kv
            if (-not $r.Eligible -or $r.TG -lt 0.93 * $bestTg) { break }
            $lastGood = $m
            if ($r.TG -gt $bestTg) { $bestTg = $r.TG }
        }
    }
    $bestN = $lastGood
    $best = Get-Best
    Write-Ok ('Best split without extras: --n-cpu-moe {0} ({1} tok/s generation)' -f $best.NCpuMoe, $best.TG)

    # 4) MTP speculative decoding (built into the Qwen4 GGUF). Costs some VRAM, so it is
    #    tested with 2 more expert layers in RAM.
    if (-not $SkipMtp) {
        foreach ($d in @(1, 2)) {
            $m = [Math]::Min(40, $bestN + 2)
            $r = Test-Candidate -NCpuMoe $m -Kv $kv -Mtp $d
            if (-not $r.Ok -and $r.Error -match 'MTP|spec|draft') { Write-Warn2 'MTP is not available with this model/build; skipping.'; break }
            if ($r.Ok -and -not $r.Eligible -and $m -lt 40) { $r = Test-Candidate -NCpuMoe ($m + 1) -Kv $kv -Mtp $d }
            elseif ($r.Eligible -and $r.VramFree -ge ($VramMarginMiB + 450) -and $m -gt 0) { $r = Test-Candidate -NCpuMoe ($m - 1) -Kv $kv -Mtp $d }
        }
    }

    # 5) Bigger micro-batch: much faster prompt processing when experts live in RAM.
    if (-not $SkipUbatch) {
        $b = Get-Best
        $m = $b.NCpuMoe
        $r = Test-Candidate -NCpuMoe $m -Kv $b.Kv -Ubatch 2048 -Mtp $b.Mtp
        $tries = 0
        while ($r.Ok -and -not $r.Eligible -and $m -lt 40 -and $tries -lt 2) {
            $m++; $tries++
            $r = Test-Candidate -NCpuMoe $m -Kv $b.Kv -Ubatch 2048 -Mtp $b.Mtp
        }
    }

    $best = Get-Best
    Write-Step ('Winner: {0}  ->  {1} tok/s generation, {2} tok/s prompt, {3}/{4} MiB VRAM' -f $best.Label, $best.TG, $best.PP, $best.VramUsed, $best.VramTotal)
    Save-TunedConfig -Best $best -Version $version -Gpu $base
    Write-ResultsFile -Best $best -Version $version -Gpu $base -BaselineUsed $baselineUsed

    Write-Step 'Applying the winning config and preloading the model'
    [void](Set-ModelConfig -Context $ContextSize -Flags $best.Flags -Keep $KeepAlive)
    $w = Invoke-Benchmark -MaxTokens 8 -TimeoutSec 1500
    if ($w.Ok) { Write-Ok 'Model is loaded and ready.' } else { Write-Warn2 ('Preload failed: ' + $w.Error) }
    if ($InstallStartupShortcut) { Install-StartupShortcutFile }
    Write-Host ''
    Write-Host 'Done. Use the model at http://localhost:12434/engines/v1 (OpenAI-compatible), model name:' -ForegroundColor Green
    Write-Host ('  {0}' -f $Model) -ForegroundColor Green
    Write-Host 'After a reboot or Docker Desktop restart, run Start-Qwen4.cmd (DMR forgets these settings).' -ForegroundColor Green
    return 0
}

function Invoke-Start {
    Start-DockerDesktopIfNeeded
    Write-Step 'Waiting for Docker Model Runner'
    if (-not (Wait-DmrApi -TimeoutSec 600)) { Write-Fail "Docker Model Runner is not reachable at $ApiBase."; return 1 }
    $cfg = Read-TunedConfig
    $versions = @($LlamaCppVersions)
    if ($cfg -and $cfg.llamaCppVersion) { $versions = @([string]$cfg.llamaCppVersion) + @($versions | Where-Object { $_ -ne [string]$cfg.llamaCppVersion }) }
    $st = Wait-CudaBackend -WaitMinutes 3
    if (-not $st) { Write-Fail 'GPU-backed inference is off in Docker Desktop.'; return 1 }
    $version = Install-LlamaCppBuild -Versions $versions
    if (-not $version) { Write-Fail 'Could not install a Qwen4-capable llama.cpp build.'; return 1 }
    if ($PinVersion) { Set-PinnedVersion $version }

    $ctx = $ContextSize
    $keep = $KeepAlive
    if ($cfg) {
        $flags = @($cfg.runtimeFlags | ForEach-Object { [string]$_ })
        if ($cfg.contextSize -and -not $script:Bound.ContainsKey('ContextSize')) { $ctx = [int]$cfg.contextSize }
        if ($cfg.contextSize -and $script:Bound.ContainsKey('ContextSize') -and [int]$cfg.contextSize -ne $ContextSize) {
            Write-Warn2 ('-ContextSize {0} differs from the tuned {1}; re-run Tune with this size for the best split.' -f $ContextSize, $cfg.contextSize)
        }
        if ($cfg.keepAlive -and -not $script:Bound.ContainsKey('KeepAlive')) { $keep = [string]$cfg.keepAlive }
        Write-Log ('Using tuned config from {0} ({1})' -f $cfg.tunedAt, $ConfigPath)
    }
    else {
        Write-Warn2 'No qwen4-config.json yet (run Tune-Qwen4.cmd once). Using a conservative default split.'
        $flags = New-RuntimeFlags -NCpuMoe 26 -Kv 'q8_0'
    }
    Write-Step 'Applying config and preloading the model'
    [void](Set-ModelConfig -Context $ctx -Flags $flags -Keep $keep)
    $w = Invoke-Benchmark -MaxTokens 64 -TimeoutSec 1500
    if (-not $w.Ok) { Write-Fail ('Model failed to load: ' + $w.Error); return 1 }
    $gpu = Get-GpuInfo
    $vr = ''
    if ($gpu) { $vr = (' | VRAM {0}/{1} MiB' -f $gpu.UsedMiB, $gpu.TotalMiB) }
    Write-Ok ('Qwen4 ready: {0} tok/s generation, {1} tok/s prompt{2}' -f ([Math]::Round($w.TG, 1)), ([Math]::Round($w.PP, 0)), $vr)
    if ($InstallStartupShortcut) { Install-StartupShortcutFile }
    return 0
}

function Invoke-Reset {
    if (Wait-DmrApi -TimeoutSec 60) {
        [void](Set-ModelConfig -Context 0 -Flags @())
        Write-Ok 'Removed the custom model config from Docker Model Runner.'
    }
    if ($script:IsWin) {
        $lnk = Join-Path ([Environment]::GetFolderPath('Startup')) 'Qwen4 - Docker Model Runner.lnk'
        if (Test-Path $lnk) { Remove-Item $lnk -Force; Write-Ok 'Removed the startup shortcut.' }
        $cur = [Environment]::GetEnvironmentVariable('LLAMA_SERVER_VERSION', 'User')
        $mine = ''
        if (Test-Path $script:PinMarker) { $mine = ([System.IO.File]::ReadAllText($script:PinMarker)).Trim() }
        if ($cur -and $mine -and $cur -eq $mine) {
            [Environment]::SetEnvironmentVariable('LLAMA_SERVER_VERSION', $null, 'User')
            Write-Ok 'Removed the LLAMA_SERVER_VERSION user variable.'
        }
        elseif ($cur) { Write-Log ("LLAMA_SERVER_VERSION={0} was not set by this script (or was changed since); leaving it." -f $cur) }
        if (Test-Path $script:PinMarker) { Remove-Item $script:PinMarker -Force -ErrorAction SilentlyContinue }
    }
    Write-Log 'Restart Docker Desktop to return to its bundled llama.cpp build.'
    return 0
}

# ----------------------------------------------------------------------------- main

Write-Log ("Qwen4-DMR {0} | model {1} | ctx {2} | API {3}" -f $Mode, $Model, $ContextSize, $ApiBase) 'White'
$code = 1
try {
    switch ($Mode) {
        'Tune'   { $code = @(Invoke-Tune)[-1] }
        'Start'  { $code = @(Invoke-Start)[-1] }
        'Status' { Show-Status; $code = 0 }
        'Reset'  { $code = @(Invoke-Reset)[-1] }
    }
    if ($code -isnot [int]) { $code = 1 }
}
catch {
    Write-Fail $_.Exception.Message
    $code = 1
}
finally {
    $script:Http.Dispose()
}
exit $code
