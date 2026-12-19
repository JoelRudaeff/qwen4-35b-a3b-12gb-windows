<#
.SYNOPSIS
    Run Qwen4-35B-A3B on an RTX 4070 Ti (12 GB) with upstream llama.cpp, reusing the model
    files Docker Model Runner already downloaded.

.DESCRIPTION
    Docker Model Runner cannot load Qwen4 yet: the newest llama.cpp image Docker publishes
    (v1.0.0, Nov 13) predates Qwen4 support (llama.cpp, Dec 3). This script uses the official
    llama.cpp Windows CUDA build from GitHub instead and serves an OpenAI-compatible API plus
    a chat web UI on http://127.0.0.1:8080.

      Tune    First run: download + verify llama.cpp (b13432, CUDA 13.5), then start the server
              with different GPU/RAM splits (--n-cpu-moe), MTP speculative decoding, a larger
              micro-batch and the GPU expert cache (--moe-cache-mib); benchmark each, save the
              fastest config that leaves VRAM headroom, and start the server with it.
      Optimize  After Tune: compare how the CPU-side weights are loaded (mmap / load-mode none /
              load-mode dio), keep the fastest that leaves enough RAM free, and turn on the SSD
              prompt cache (--cache-disk) on an SSD/NVMe drive.
      Refine  After Optimize: test CPU threads, thread pinning, priority, polling, the expert-cache
              miss policy, MTP and a 4096 micro-batch (3 runs each, baseline measured twice for
              noise); keep only changes that beat the noise, then restart the server.
      AgentOn / AgentOff
              Turn llama-server's built-in agent tools (read/write/edit files, search, run shell
              commands) on or off for the web chat, then restart. -ToolsDir sets the working folder
              (default: your user folder).
      EngineStrata / EngineLlama
              Choose the default engine (saved in the config) and start it. Strata
              (D:\Strata, preset Qwen4-Q4XL, port 8081) generates ~40% faster on this PC;
              llama.cpp (port 8080) reads prompts ~2x faster and has the web chat agent tools.
      Run     Start the default engine with the saved config (use after a reboot).
      Stop    Stop the server. With the SSD prompt cache on, the server is stopped cleanly so it
              writes the prompts still held in RAM to disk first.
      Status  Show server state, saved config, VRAM, RAM and the SSD prompt cache.
#>
[CmdletBinding()]
param(
    [ValidateSet('Tune', 'Optimize', 'Refine', 'Run', 'Stop', 'Status', 'AgentOn', 'AgentOff', 'EngineStrata', 'EngineLlama', 'SendBreak')]
    [string]$Mode = 'Run',
    [int]$ContextSize = 65536,
    [int]$Port = 8080,
    [string]$Alias = 'qwen4',
    [int]$VramMarginMiB = 500,
    [string]$ReasoningEffort = '',
    [ValidateRange(0, 40)]
    [int]$StartCpuMoe = 32,
    [switch]$SkipMtp,
    [switch]$SkipUbatch,
    [switch]$SkipCache,
    [switch]$InstallStartupShortcut,
    [string]$ModelPath = '',
    [string]$LlamaDir = '',
    [string]$LlamaBuild = 'b13432',
    [string]$LlamaSha256 = '',
    [string]$CudartSha256 = '',
    [switch]$AllowUnverified,
    [string]$PromptCacheDir = '',
    [int]$PromptCacheMaxMiB = 20480,
    [int]$RamMarginMiB = 1536,
    [int]$TargetPid = 0,
    [string]$ToolsDir = ''
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

# Internal mode, run by Stop-LlamaServer in a hidden helper process. llama-server writes its prompt
# cache to the SSD only when it shuts down cleanly (Ctrl+C / Ctrl+Break), and it runs in a console
# of its own, so the helper leaves its own console, attaches to the server's and raises Ctrl+Break
# there. The console window of the calling script is not touched.
if ($Mode -eq 'SendBreak') {
    $rc = 12
    try {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class Q4ConsoleBreak {
    public delegate bool Handler(uint ctrlType);
    [DllImport("kernel32.dll")] static extern bool FreeConsole();
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool AttachConsole(uint pid);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool SetConsoleCtrlHandler(Handler h, bool add);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool GenerateConsoleCtrlEvent(uint ctrlEvent, uint group);
    static readonly Handler Keep = delegate(uint t) { return true; };
    public static int Send(uint pid) {
        FreeConsole();
        if (!AttachConsole(pid)) { return 10; }
        SetConsoleCtrlHandler(Keep, true);
        bool ok = GenerateConsoleCtrlEvent(1, 0);
        System.Threading.Thread.Sleep(500);
        FreeConsole();
        return ok ? 0 : 11;
    }
}
'@
        $rc = [Q4ConsoleBreak]::Send([uint32]$TargetPid)
    }
    catch { $rc = 12 }
    exit $rc
}
if ($ReasoningEffort -and (@('low', 'high', 'xhigh') -notcontains $ReasoningEffort)) {
    Write-Host '-ReasoningEffort must be low, high or xhigh (or left empty).' -ForegroundColor Red
    exit 2
}
$script:IsWin = ([System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT)
$script:Here = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
# The scripts live in <folder>\scripts; config, results, logs and llama.cpp stay in <folder>.
if ((Split-Path -Leaf $script:Here) -ieq 'scripts') { $script:Here = Split-Path -Parent $script:Here }
if (-not $LlamaDir) { $LlamaDir = Join-Path $script:Here 'llama.cpp' }
$script:ServerExe = Join-Path $LlamaDir 'llama-server.exe'
$script:ConfigPath = Join-Path $script:Here 'qwen4-llama-config.json'
$script:ResultsPath = Join-Path $script:Here 'tuning-results.md'
$script:LogPath = Join-Path $script:Here 'qwen4-llama.log'
$script:ServerLog = Join-Path $script:Here 'llama-server.log'
$script:Results = New-Object System.Collections.ArrayList
$script:ServerProc = $null
$script:Bound = $PSBoundParameters
$script:Mmproj = $null
$script:VramFloor = $VramMarginMiB

# Official release assets and their SHA-256 digests (from the GitHub release API), pinned for
# b13432. For another build pass -LlamaSha256 and -CudartSha256 (from that release's page);
# without them nothing is downloaded unless -AllowUnverified is given.
$script:Assets = @(
    @{ Name = "llama-$LlamaBuild-bin-win-cuda-13.5-x64.zip"; Sha = $(if ($LlamaSha256) { $LlamaSha256 } elseif ($LlamaBuild -eq 'b13432') { 'eb52f31af611364805332fd376d51383d074cc90504767af86d24721b7275235' } else { '' }) },
    @{ Name = 'cudart-llama-bin-win-cuda-13.5-x64.zip'; Sha = $(if ($CudartSha256) { $CudartSha256 } elseif ($LlamaBuild -eq 'b13432') { 'c2bf4cc202bfbaaa7a0b75f5082457c3811326947bb216059b72839d844e9cba' } else { '' }) }
)

Add-Type -AssemblyName System.Net.Http
try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { }
$handler = New-Object System.Net.Http.HttpClientHandler
$handler.UseProxy = $false
$script:Http = New-Object System.Net.Http.HttpClient -ArgumentList $handler
$script:Http.Timeout = [System.Threading.Timeout]::InfiniteTimeSpan

# ----------------------------------------------------------------------------- output

function Write-Log {
    param([string]$Message, [string]$Color = 'Gray')
    $line = '[{0}] {1}' -f (Get-Date -Format 'HH:mm:ss'), $Message
    Write-Host $line -ForegroundColor $Color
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

# ----------------------------------------------------------------------------- HTTP

function Invoke-Api {
    param([string]$Method = 'GET', [string]$Url, $Body = $null, [int]$TimeoutSec = 60, [int]$Attempts = 2)
    $json = $null
    if ($null -ne $Body) { if ($Body -is [string]) { $json = $Body } else { $json = ConvertTo-Json -InputObject $Body -Depth 10 -Compress } }
    $result = $null
    for ($attempt = 1; $attempt -le $Attempts; $attempt++) {
        $req = New-Object System.Net.Http.HttpRequestMessage -ArgumentList (New-Object System.Net.Http.HttpMethod -ArgumentList $Method), $Url
        if ($null -ne $json) { $req.Content = New-Object System.Net.Http.StringContent -ArgumentList $json, ([System.Text.Encoding]::UTF8), 'application/json' }
        if ($script:ApiKey -and $Url.StartsWith((Get-BaseUrl) + '/')) { $req.Headers.Authorization = New-Object System.Net.Http.Headers.AuthenticationHeaderValue -ArgumentList 'Bearer', $script:ApiKey }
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
            if ($attempt -lt $Attempts) { Start-Sleep -Seconds 2 }
        }
        finally { $cts.Dispose(); $req.Dispose() }
    }
    return $result
}

function Get-BaseUrl { return ('http://127.0.0.1:{0}' -f $Port) }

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

function Get-RamInfo {
    if (-not $script:IsWin) { return $null }
    try {
        $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
        return [pscustomobject]@{ FreeMiB = [int]($os.FreePhysicalMemory / 1024); TotalMiB = [int]($os.TotalVisibleMemorySize / 1024) }
    }
    catch { return $null }
}

function Get-DriveMedia([string]$Letter) {
    if (-not $script:IsWin) { return 'unknown' }
    try {
        $disk = Get-Partition -DriveLetter $Letter -ErrorAction Stop | Get-Disk -ErrorAction Stop
        $pd = Get-PhysicalDisk -ErrorAction Stop | Where-Object { [string]$_.DeviceId -eq [string]$disk.Number } | Select-Object -First 1
        if ($pd) { return ('{0} {1}' -f $pd.MediaType, $pd.BusType).Trim() }
    }
    catch { }
    return 'unknown'
}

# ----------------------------------------------------------------------------- llama.cpp install

function Install-LlamaCpp {
    if (Test-Path $script:ServerExe) { Write-Ok ('llama.cpp found: {0}' -f $script:ServerExe); return $true }
    $dl = Join-Path $script:Here 'downloads'
    if (-not (Test-Path $dl)) { New-Item -ItemType Directory -Path $dl -Force | Out-Null }
    $missing = @($script:Assets | Where-Object { -not $_.Sha })
    if ($missing.Count -gt 0 -and -not $AllowUnverified) {
        Write-Fail ('No SHA-256 known for llama.cpp {0}. Pass -LlamaSha256 and -CudartSha256 (from the release page), or -AllowUnverified to run it unchecked.' -f $LlamaBuild)
        return $false
    }
    if (-not (Test-Path $LlamaDir)) { New-Item -ItemType Directory -Path $LlamaDir -Force | Out-Null }
    foreach ($a in $script:Assets) {
        $name = $a.Name
        $url = 'https://github.com/ggml-org/llama.cpp/releases/download/{0}/{1}' -f $LlamaBuild, $name
        $zip = Join-Path $dl $name
        Write-Step ('Downloading {0}' -f $url)
        $ok = $false
        for ($try = 1; $try -le 3 -and -not $ok; $try++) {
            try {
                Invoke-WebRequest -Uri $url -OutFile $zip -UseBasicParsing
                $ok = $true
            }
            catch { Write-Warn2 ('download attempt {0} failed: {1}' -f $try, $_.Exception.Message); Start-Sleep -Seconds 5 }
        }
        if (-not $ok) { Write-Fail ('Could not download {0}' -f $url); return $false }
        if ($a.Sha) {
            $h = (Get-FileHash -Path $zip -Algorithm SHA256).Hash.ToLowerInvariant()
            if ($h -ne $a.Sha.ToLowerInvariant()) { Write-Fail ('SHA-256 mismatch for {0} (got {1}). Not using it.' -f $name, $h); Remove-Item -Path $zip -Force -ErrorAction SilentlyContinue; return $false }
            Write-Ok ('Verified SHA-256 of {0}' -f $name)
        }
        else { Write-Warn2 ('-AllowUnverified: using {0} WITHOUT checking its SHA-256.' -f $name) }
        Expand-Archive -Path $zip -DestinationPath $LlamaDir -Force
        Remove-Item -Path $zip -Force -ErrorAction SilentlyContinue
    }
    if (-not (Test-Path $script:ServerExe)) {
        $found = Get-ChildItem -Path $LlamaDir -Recurse -Filter 'llama-server.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($found) { $script:ServerExe = $found.FullName }
    }
    if (-not (Test-Path $script:ServerExe)) { Write-Fail 'llama-server.exe not found after extracting.'; return $false }
    Write-Ok ('Installed llama.cpp {0} to {1}' -f $LlamaBuild, $LlamaDir)
    return $true
}

function Find-Model {
    if ($ModelPath) { if (Test-Path $ModelPath) { return (Resolve-Path $ModelPath).Path } else { return $null } }
    if (-not $env:USERPROFILE) { return $null }
    $root = Join-Path $env:USERPROFILE '.docker\models\bundles'
    if (-not (Test-Path $root)) { return $null }
    $c = Get-ChildItem -Path $root -Recurse -Filter 'Qwen4-35B-A3B*.gguf' -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -notmatch 'mmproj' -and ($_.Name -notmatch '-0000[2-9]-of-') } |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($c) { return $c.FullName }
    return $null
}

function Find-Mmproj([string]$Model) {
    $dir = Split-Path -Parent $Model
    $m = Get-ChildItem -Path $dir -Filter '*mmproj*.gguf' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($m) { return $m.FullName }
    return $null
}

# ----------------------------------------------------------------------------- server process

function ConvertTo-ArgString([string[]]$ArgList) {
    $parts = foreach ($a in $ArgList) {
        if ($a -eq '') { '""' }
        # Windows argument rules: backslashes before a quote are doubled and the quote escaped,
        # and a run of backslashes at the end is doubled too, so that it does not escape the
        # closing quote ("D:\my cache\" would otherwise swallow the next argument).
        elseif ($a -match '[\s"]') { '"' + (($a -replace '(\\*)"', '$1$1\"') -replace '(\\+)$', '$1$1') + '"' }
        else { $a }
    }
    return ($parts -join ' ')
}

function Get-ProcCommandLine([int]$ProcId) {
    if (-not $script:IsWin) { return '' }
    try { return [string](Get-CimInstance -ClassName Win32_Process -Filter ('ProcessId={0}' -f $ProcId) -ErrorAction Stop).CommandLine }
    catch { return '' }
}

function Send-ConsoleBreak([int]$ProcId) {
    $self = $PSCommandPath
    if (-not $self) { $self = Join-Path $script:Here 'scripts\Qwen4-Llama.ps1' }
    try {
        $argList = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', ('"{0}"' -f $self), '-Mode', 'SendBreak', '-TargetPid', [string]$ProcId)
        $h = Start-Process -FilePath 'powershell.exe' -ArgumentList $argList -WindowStyle Hidden -PassThru
        $null = $h.Handle
        if (-not $h.WaitForExit(30000)) { try { $h.Kill() } catch { }; return -2 }
        return [int]$h.ExitCode
    }
    catch { return -1 }
}

function Stop-LlamaServer {
    # Only llama-server processes started from this folder's llama.cpp build are stopped.
    $procs = New-Object System.Collections.ArrayList
    if ($script:ServerProc) {
        try { if (-not $script:ServerProc.HasExited) { [void]$procs.Add($script:ServerProc) } } catch { }
        $script:ServerProc = $null
    }
    if ($script:IsWin) {
        $exe = $script:ServerExe
        foreach ($p in @(Get-Process -Name 'llama-server' -ErrorAction SilentlyContinue)) {
            $path = $null
            try { $path = $p.Path } catch { }
            $known = @($procs | Where-Object { $_.Id -eq $p.Id }).Count -gt 0
            if ($path -and ($path -ieq $exe) -and -not $known) { [void]$procs.Add($p) }
        }
    }
    foreach ($p in $procs) {
        try {
            if ($p.HasExited) { continue }
            # With the SSD prompt cache on, a clean shutdown writes the cached prompts to disk first;
            # a forced stop would lose the ones still in RAM. Only servers this script started
            # (they log to its llama-server.log, in a console of their own) get the Ctrl+Break.
            $cmdLine = ''
            if ($script:IsWin) { $cmdLine = Get-ProcCommandLine $p.Id }
            if ($cmdLine -and $cmdLine.Contains('--cache-disk') -and ($cmdLine.IndexOf($script:ServerLog, [System.StringComparison]::OrdinalIgnoreCase) -ge 0)) {
                Write-Log ('Stopping llama-server (pid {0}) cleanly so it saves its prompt cache to disk...' -f $p.Id)
                $rc = Send-ConsoleBreak $p.Id
                $waitMs = 120000
                if ($rc -ne 0) { $waitMs = 10000 }
                if ($p.WaitForExit($waitMs)) { Write-Ok '  stopped cleanly; prompt cache saved.'; continue }
                Write-Warn2 ('  no clean exit (helper code {0}); forcing it to stop.' -f $rc)
            }
            Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
            [void]$p.WaitForExit(20000)
        }
        catch { }
    }
    Start-Sleep -Seconds 2
}

function Test-PortBusy([int]$P) {
    $c = New-Object System.Net.Sockets.TcpClient
    try { $iar = $c.BeginConnect('127.0.0.1', $P, $null, $null); $ok = $iar.AsyncWaitHandle.WaitOne(500); if ($ok) { $c.EndConnect($iar) }; return $ok }
    catch { return $false }
    finally { $c.Close() }
}

function New-ServerArgs {
    param([string]$Model, [int]$NCpuMoe, [string]$Kv = 'q8_0', [int]$Ubatch = 0, [int]$Mtp = 0, [int]$CacheMiB = 0)
    $a = New-Object System.Collections.Generic.List[string]
    foreach ($x in @('-m', $Model, '--host', '127.0.0.1', '--port', [string]$Port, '--alias', $Alias,
            '-c', [string]$ContextSize, '-ngl', '99', '--fit', 'off', '-np', '1', '--n-cpu-moe', [string]$NCpuMoe,
            '--cache-ram', '2048', '--metrics')) { $a.Add($x) }
    if ($Kv -and $Kv -ne 'f16') { foreach ($x in @('-ctk', $Kv, '-ctv', $Kv)) { $a.Add($x) } }
    if ($Ubatch -gt 0) { foreach ($x in @('-b', [string]([Math]::Max(2048, $Ubatch)), '-ub', [string]$Ubatch)) { $a.Add($x) } }
    if ($Mtp -gt 0) { foreach ($x in @('--spec-type', 'draft-mtp', '--spec-draft-n-max', [string]$Mtp)) { $a.Add($x) } }
    if ($CacheMiB -gt 0) { foreach ($x in @('--moe-cache-mib', [string]$CacheMiB)) { $a.Add($x) } }
    if ($script:Mmproj) { foreach ($x in @('--mmproj', $script:Mmproj, '--no-mmproj-offload')) { $a.Add($x) } }
    foreach ($x in @('--temp', '1.0', '--top-p', '0.95', '--top-k', '20', '--min-p', '0')) { $a.Add($x) }
    if ($ReasoningEffort) { $a.Add('--chat-template-kwargs'); $a.Add('{"reasoning_effort":"' + $ReasoningEffort + '"}') }
    return , $a.ToArray()
}

function Start-LlamaServer {
    param([string[]]$ServerArgs, [int]$TimeoutSec = 900, [switch]$Visible, [string]$WorkDir = '')
    Stop-LlamaServer
    Stop-StrataServer
    if (Test-PortBusy $Port) { return [pscustomobject]@{ Ok = $false; Error = ("port {0} is already in use by another program (use -Port)" -f $Port); LoadSec = 0 } }
    # Only the built-in chat page (same origin) may call the server from a browser. llama-server's
    # default is CORS '*' with credentials, which lets any website read /slots and use the model.
    $full = @($ServerArgs)
    if ($full -notcontains '--cors-origins') { $full += @('--cors-origins', 'localhost') }
    $full += @('--log-file', $script:ServerLog)
    try { if (Test-Path $script:ServerLog) { Remove-Item $script:ServerLog -Force -ErrorAction SilentlyContinue } } catch { }
    $argLine = ConvertTo-ArgString $full
    # The agent tools (file and shell tools) work relative to the server's working folder.
    $wd = Split-Path -Parent $script:ServerExe
    if ($WorkDir -and (Test-Path $WorkDir)) { $wd = $WorkDir }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    if ($script:IsWin) {
        $style = 'Hidden'
        if ($Visible) { $style = 'Minimized' }
        $script:ServerProc = Start-Process -FilePath $script:ServerExe -ArgumentList $argLine -WorkingDirectory $wd -WindowStyle $style -PassThru
    }
    else {
        $script:ServerProc = Start-Process -FilePath $script:ServerExe -ArgumentList $argLine -WorkingDirectory $wd -PassThru
    }
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 1500
        if ($script:ServerProc.HasExited) {
            $tail = Get-ServerLogTail
            return [pscustomobject]@{ Ok = $false; Error = ('server exited (code {0}): {1}' -f $script:ServerProc.ExitCode, $tail); LoadSec = [Math]::Round($sw.Elapsed.TotalSeconds, 1) }
        }
        $h = Invoke-Api -Url ((Get-BaseUrl) + '/health') -TimeoutSec 5 -Attempts 1
        if ($h.Ok) { return [pscustomobject]@{ Ok = $true; Error = ''; LoadSec = [Math]::Round($sw.Elapsed.TotalSeconds, 1) } }
    }
    Stop-LlamaServer
    return [pscustomobject]@{ Ok = $false; Error = ('server did not become ready within {0} s' -f $TimeoutSec); LoadSec = $TimeoutSec }
}

function Get-ServerLogTail {
    if (-not (Test-Path $script:ServerLog)) { return '' }
    try {
        $lines = @(Get-Content -Path $script:ServerLog -Tail 200 -ErrorAction Stop | Where-Object { $_ -match '(error|failed|out of memory|unable|cudaMalloc|unknown|invalid)' })
        return (($lines | Select-Object -Last 3) -join ' / ')
    }
    catch { return '' }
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
    param([int]$MaxTokens = 192, [int]$TimeoutSec = 600)
    $body = [ordered]@{
        model = $Alias; messages = @(@{ role = 'user'; content = $script:BenchPrompt })
        max_tokens = $MaxTokens; temperature = 1.0; top_p = 0.95; top_k = 20; min_p = 0; seed = 42
        ignore_eos = $true; cache_prompt = $false; stream = $false
    }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $r = Invoke-Api -Method POST -Url ((Get-BaseUrl) + '/v1/chat/completions') -Body $body -TimeoutSec $TimeoutSec
    $sw.Stop()
    $out = [pscustomobject]@{ Ok = $false; PP = 0.0; TG = 0.0; DraftN = 0; DraftOk = 0; Error = ''; Text = '' }
    if (-not $r.Ok) {
        $err = $r.Text
        $e = Get-Prop $r.Json 'error'
        if ($e) { $m = Get-Prop $e 'message'; if ($m) { $err = $m } }
        $out.Error = ('HTTP {0}: {1}' -f $r.Status, ([string]$err).Trim())
        return $out
    }
    $t = Get-Prop $r.Json 'timings'
    if ($t) {
        $out.PP = [double](Get-Prop $t 'prompt_per_second')
        $out.TG = [double](Get-Prop $t 'predicted_per_second')
        $dn = Get-Prop $t 'draft_n'; if ($dn) { $out.DraftN = [int]$dn }
        $da = Get-Prop $t 'draft_n_accepted'; if ($da) { $out.DraftOk = [int]$da }
    }
    else {
        $u = Get-Prop $r.Json 'usage'
        if ($u -and $sw.Elapsed.TotalSeconds -gt 0) { $out.TG = [int](Get-Prop $u 'completion_tokens') / $sw.Elapsed.TotalSeconds }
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
    if (-not $R.Ok -or $R.TG -le 0) { return 0.0 }
    $pp = $R.PP
    if ($pp -le 0) { $pp = 500 }
    return [Math]::Round(1000.0 / (4000.0 / $pp + 800.0 / $R.TG), 2)
}

function Test-Candidate {
    param([string]$Model, [int]$NCpuMoe, [string]$Kv = 'q8_0', [int]$Ubatch = 0, [int]$Mtp = 0, [int]$CacheMiB = 0, [string[]]$Extra = @(), [int]$Runs = 1, [int]$GenTokens = 192)
    $label = "n-cpu-moe=$NCpuMoe kv=$Kv"
    if ($Ubatch -gt 0) { $label += " ubatch=$Ubatch" }
    if ($Mtp -gt 0) { $label += " mtp=$Mtp" }
    if ($CacheMiB -gt 0) { $label += " moe-cache=${CacheMiB}MiB" }
    if ($Extra -and $Extra.Count -gt 0) { $label += ' ' + ($Extra -join ' ') }
    Write-Step ('Testing {0}' -f $label)
    $args2 = New-ServerArgs -Model $Model -NCpuMoe $NCpuMoe -Kv $Kv -Ubatch $Ubatch -Mtp $Mtp -CacheMiB $CacheMiB
    if ($Extra -and $Extra.Count -gt 0) { $args2 = @($args2) + @($Extra) }
    $res = [pscustomobject]@{
        Id = $script:Results.Count; Label = $label; NCpuMoe = $NCpuMoe; Kv = $Kv; Ubatch = $Ubatch; Mtp = $Mtp; CacheMiB = $CacheMiB
        Args = $args2; Ok = $false; Eligible = $false; PP = 0.0; TG = 0.0; LoadSec = 0.0; DraftRate = $null
        VramUsed = 0; VramTotal = 0; VramFree = 0; RamFree = -1; Score = 0.0; Error = ''
    }
    $s = Start-LlamaServer -ServerArgs $args2 -TimeoutSec 900
    $res.LoadSec = $s.LoadSec
    if (-not $s.Ok) { $res.Error = $s.Error; Write-Fail ('  failed to start: ' + $res.Error); [void]$script:Results.Add($res); Stop-LlamaServer; return $res }
    $warm = Invoke-Benchmark -MaxTokens 32 -TimeoutSec 900
    $b = $null
    $runsOk = New-Object System.Collections.ArrayList
    if ($warm.Ok) {
        for ($k = 0; $k -lt [Math]::Max(1, $Runs); $k++) {
            $b = Invoke-Benchmark -MaxTokens $GenTokens -TimeoutSec 900
            if (-not $b.Ok) { break }
            [void]$runsOk.Add($b)
        }
    }
    if ($b -and $b.Ok -and $runsOk.Count -gt 1) {
        # average the runs (the first one already follows a warm-up request)
        $b = [pscustomobject]@{
            Ok = $true; Error = ''; Text = $runsOk[0].Text
            PP = ($runsOk | Measure-Object -Property PP -Average).Average
            TG = ($runsOk | Measure-Object -Property TG -Average).Average
            DraftN = [int]($runsOk | Measure-Object -Property DraftN -Sum).Sum
            DraftOk = [int]($runsOk | Measure-Object -Property DraftOk -Sum).Sum
        }
        $tgs = ($runsOk | ForEach-Object { [Math]::Round($_.TG, 1) }) -join ' / '
        Write-Log ('  runs: generation {0} tok/s' -f $tgs)
    }
    if (-not $warm.Ok -or -not $b.Ok) {
        if ($warm.Ok) { $res.Error = $b.Error } else { $res.Error = $warm.Error }
        $tail = Get-ServerLogTail
        if ($tail) { $res.Error += ' | log: ' + $tail }
        Write-Fail ('  benchmark failed: ' + $res.Error)
        [void]$script:Results.Add($res); Stop-LlamaServer; return $res
    }
    $res.Ok = $true
    $res.PP = [Math]::Round($b.PP, 1)
    $res.TG = [Math]::Round($b.TG, 2)
    if ($b.DraftN -gt 0) { $res.DraftRate = [Math]::Round($b.DraftOk / [double]$b.DraftN, 2) }
    $gpu = Get-GpuInfo
    if ($gpu) { $res.VramUsed = $gpu.UsedMiB; $res.VramTotal = $gpu.TotalMiB; $res.VramFree = $gpu.TotalMiB - $gpu.UsedMiB }
    else { $res.VramFree = $VramMarginMiB }
    $ram = Get-RamInfo
    if ($ram) { $res.RamFree = $ram.FreeMiB }
    $res.Score = Get-Score $res
    $res.Eligible = ($res.VramFree -ge $script:VramFloor) -and ($res.RamFree -lt 0 -or $res.RamFree -ge $RamMarginMiB)
    $msg = '  prompt {0} tok/s | generation {1} tok/s | VRAM {2}/{3} MiB (free {4}) | load {5}s' -f $res.PP, $res.TG, $res.VramUsed, $res.VramTotal, $res.VramFree, $res.LoadSec
    if ($res.RamFree -ge 0) { $msg += (' | RAM free {0} MiB' -f $res.RamFree) }
    if ($null -ne $res.DraftRate) { $msg += (' | MTP acceptance {0}' -f $res.DraftRate) }
    if ($res.Eligible) { Write-Ok $msg } else { Write-Warn2 ($msg + ' -> not enough VRAM/RAM headroom') }
    Stop-LlamaServer
    [void]$script:Results.Add($res)
    return $res
}

function Get-Best {
    $e = @($script:Results | Where-Object { $_.Eligible })
    if ($e.Count -eq 0) { return $null }
    return ($e | Sort-Object -Property Score -Descending | Select-Object -First 1)
}

# ----------------------------------------------------------------------------- config + results

function Save-TunedConfig {
    param($Best, [string]$Model, $Gpu, [string[]]$FinalArgs = @())
    $cfg = [ordered]@{
        llamaBuild = $LlamaBuild; serverExe = $script:ServerExe; model = $Model; port = $Port; alias = $Alias
        contextSize = $ContextSize; serverArgs = $(if ($FinalArgs.Count -gt 0) { @($FinalArgs) } else { @($Best.Args) }); tunedAt = (Get-Date).ToString('yyyy-MM-dd HH:mm')
        gpu = $(if ($Gpu) { $Gpu.Name } else { '' }); driver = $(if ($Gpu) { $Gpu.Driver } else { '' })
        result = [ordered]@{ label = $Best.Label; promptTokPerS = $Best.PP; genTokPerS = $Best.TG; vramUsedMiB = $Best.VramUsed; vramTotalMiB = $Best.VramTotal }
    }
    # keep the agent-tools setting (AgentOn / AgentOff) and the engine choice across re-tuning
    $old = Read-TunedConfig
    $cfg['agentTools'] = ($old -and (Get-Prop $old 'agentTools') -eq $true)
    $cfg['toolsDir'] = $(if ($old) { [string](Get-Prop $old 'toolsDir') } else { '' })
    $eng = $(if ($old) { [string](Get-Prop $old 'defaultEngine') } else { '' })
    if ($eng) { $cfg['defaultEngine'] = $eng }
    [System.IO.File]::WriteAllText($script:ConfigPath, (ConvertTo-Json -InputObject $cfg -Depth 10), (New-Object System.Text.UTF8Encoding -ArgumentList $false))
    Write-Ok ('Saved config to {0}' -f $script:ConfigPath)
}

function Read-TunedConfig {
    if (-not (Test-Path $script:ConfigPath)) { return $null }
    try { return (Get-Content -Path $script:ConfigPath -Raw | ConvertFrom-Json) } catch { return $null }
}

# Agent tools: llama-server's built-in tools (read_file, file_glob_search, grep_search,
# exec_shell_command, write_file, edit_file, get_info) that the web chat can let the model call.
# With tools on, llama-server only accepts browser requests from its own page (CORS localhost),
# and an API key is required too: without one, any program on this PC could call the tools
# endpoint and run shell commands without the web page's approval step. The key lives outside
# this folder (%LOCALAPPDATA%\qwen4\llama-api-key.txt); paste it once into the chat's settings.
$script:ApiKey = ''
$script:ApiKeyFile = $(if ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA 'qwen4\llama-api-key.txt' } else { Join-Path $script:Here 'llama-api-key.txt' })

function Get-ApiKey {
    if (-not (Test-Path $script:ApiKeyFile)) {
        $dir = Split-Path -Parent $script:ApiKeyFile
        if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $bytes = New-Object byte[] 24
        $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
        try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
        $key = 'q4-' + (($bytes | ForEach-Object { $_.ToString('x2') }) -join '')
        [System.IO.File]::WriteAllText($script:ApiKeyFile, $key, (New-Object System.Text.UTF8Encoding -ArgumentList $false))
        Write-Ok ('Created an API key for the agent tools: {0}' -f $script:ApiKeyFile)
    }
    $k = @(Get-Content -Path $script:ApiKeyFile | Where-Object { $_ -and -not $_.StartsWith('#') })
    if ($k.Count -eq 0) { throw ('The API key file is empty: {0}' -f $script:ApiKeyFile) }
    return $k[0].Trim()
}

function Get-AgentArgs($Cfg) {
    if ($Cfg -and (Get-Prop $Cfg 'agentTools') -eq $true) {
        $script:ApiKey = Get-ApiKey
        return @('--tools', 'all', '--api-key-file', $script:ApiKeyFile)
    }
    return @()
}

function Get-ToolsDir($Cfg) {
    $d = ''
    if ($Cfg) { $d = [string](Get-Prop $Cfg 'toolsDir') }
    if (-not $d) { $d = $env:USERPROFILE }
    return $d
}

function Set-AgentTools([bool]$On) {
    $cfg = Read-TunedConfig
    if (-not $cfg) { Write-Fail 'No qwen4-llama-config.json yet. Run Tune-Qwen4.cmd first.'; return $false }
    $cfg | Add-Member -NotePropertyName agentTools -NotePropertyValue $On -Force
    if ($ToolsDir) {
        if (-not (Test-Path $ToolsDir)) { Write-Fail ('Folder not found: {0}' -f $ToolsDir); return $false }
        $cfg | Add-Member -NotePropertyName toolsDir -NotePropertyValue ((Resolve-Path $ToolsDir).Path) -Force
    }
    [System.IO.File]::WriteAllText($script:ConfigPath, (ConvertTo-Json -InputObject $cfg -Depth 10), (New-Object System.Text.UTF8Encoding -ArgumentList $false))
    if ($On) { Write-Ok ('Agent tools turned on (working folder {0}).' -f (Get-ToolsDir $cfg)) } else { Write-Ok 'Agent tools turned off.' }
    return $true
}

# ----------------------------------------------------------------------------- Strata engine
# Strata (github.com/Niko1221/Strata, MIT) runs the same model ~40% faster at generation on this
# PC (81 vs 57 tok/s, Bench-OpenAI.ps1, 2026-12-18). Installed with Install-Strata.cmd to D:\Strata.
# ram-keep-gib=2 and STRATA_RESIDENT_HEADROOM_GIB=4 let 14 GB of experts stay in RAM (34 -> 81 tok/s).
$script:StrataDataDir = 'D:\Strata'
$script:StrataCmd = 'D:\Strata\terminal\current\bin\strata.cmd'
$script:StrataPreset = 'Qwen4-Q4XL'
$script:StrataPort = 8081
$script:StrataSets = @('ram-keep-gib=2', 'STRATA_RESIDENT_HEADROOM_GIB=4')

function Get-DefaultEngine($Cfg) {
    if ($Cfg -and [string](Get-Prop $Cfg 'defaultEngine') -eq 'strata') { return 'strata' }
    return 'llama'
}

function Set-DefaultEngine([string]$Engine) {
    $cfg = Read-TunedConfig
    if (-not $cfg) { Write-Fail 'No qwen4-llama-config.json yet. Run Tune-Qwen4.cmd first.'; return $false }
    if ($Engine -eq 'strata' -and -not (Test-Path $script:StrataCmd)) { Write-Fail ('Strata is not installed ({0}). Run Install-Strata.cmd first.' -f $script:StrataCmd); return $false }
    $cfg | Add-Member -NotePropertyName defaultEngine -NotePropertyValue $Engine -Force
    [System.IO.File]::WriteAllText($script:ConfigPath, (ConvertTo-Json -InputObject $cfg -Depth 10), (New-Object System.Text.UTF8Encoding -ArgumentList $false))
    Write-Ok ('Default engine: {0}' -f $Engine)
    return $true
}

function Invoke-Strata([string[]]$StrataArgs) {
    # strata.cmd is a batch file: run it through cmd, with the data folder on D:
    $env:STRATA_DATA_DIR = $script:StrataDataDir
    # /s with the whole line in one more pair of quotes: cmd strips exactly the outer pair and keeps
    # everything inside as written, also when an argument contains quotes.
    $line = '""' + $script:StrataCmd + '" ' + (ConvertTo-ArgString $StrataArgs) + ' 2>&1"'
    $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    $out = & cmd.exe /d /s /c $line | Out-String
    $code = $LASTEXITCODE
    $ErrorActionPreference = $prev
    return [pscustomobject]@{ Code = $code; Text = $out }
}

function Test-StrataUp {
    $h = Invoke-Api -Url ('http://127.0.0.1:{0}/health' -f $script:StrataPort) -TimeoutSec 5 -Attempts 1
    return $h.Ok
}

$script:StrataStopTried = $false

function Stop-StrataServer {
    if (-not (Test-Path $script:StrataCmd)) { return }
    # A Strata that is still loading does not answer /health yet but already holds the GPU and RAM,
    # so the first call in each run always asks Strata to stop. Later calls (every Tune / Optimize /
    # Refine test starts a server) only do it when Strata answers or its port is taken.
    $up = (Test-StrataUp) -or (Test-PortBusy $script:StrataPort)
    if (-not $up -and $script:StrataStopTried) { return }
    $script:StrataStopTried = $true
    if ($up) { Write-Log 'Stopping Strata...' } else { Write-Log 'Making sure Strata is not still loading...' }
    $r = Invoke-Strata @('launch', '--stop', '--preset', $script:StrataPreset)
    if ($r.Code -eq 0) { if ($up) { Write-Ok '  Strata stopped.' } }
    elseif ($up) { Write-Warn2 ('  strata --stop: ' + $r.Text.Trim()) }
    else { Write-Log ('  strata --stop (nothing was running): ' + $r.Text.Trim()) }
    if ($up -or $r.Code -eq 0) { Start-Sleep -Seconds 3 }
}

function Start-StrataServer {
    if (-not (Test-Path $script:StrataCmd)) { Write-Fail ('Strata is not installed ({0}). Run Install-Strata.cmd, or EngineLlama.' -f $script:StrataCmd); return 1 }
    # Strata and llama.cpp both need the whole GPU
    Stop-LlamaServer
    Stop-DockerRunner
    Write-Step ('Starting Strata (preset {0}, port {1})' -f $script:StrataPreset, $script:StrataPort)
    $a = @('launch', '--preset', $script:StrataPreset)
    foreach ($s in $script:StrataSets) { $a += @('--set', $s) }
    $a += @('--restart', '--yes', '--no-tui')
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $r = Invoke-Strata $a
    if ($r.Code -ne 0 -or -not (Test-StrataUp)) {
        $tail = (@($r.Text.Trim() -split "`r?`n") | Select-Object -Last 4) -join ' / '
        Write-Fail ('Strata did not start (code {0}): {1}' -f $r.Code, $tail)
        return 1
    }
    $gpu = Get-GpuInfo
    $vr = ''
    if ($gpu) { $vr = (' | VRAM {0}/{1} MiB' -f $gpu.UsedMiB, $gpu.TotalMiB) }
    Write-Ok ('Qwen4 on Strata ready in {0:N0}s: OpenAI API http://127.0.0.1:{1}/v1, Anthropic API http://127.0.0.1:{1}{2}' -f $sw.Elapsed.TotalSeconds, $script:StrataPort, $vr)
    Write-Host '  Close big apps (Chrome, games): Strata keeps ~14 GB of the model in RAM and Windows memory is nearly full while it runs.' -ForegroundColor Yellow
    return 0
}

function Write-ResultsFile {
    param($Best, $Gpu, $BaselineUsed, [string]$Model, [string]$Title = '', [switch]$Append)
    $sb = New-Object System.Text.StringBuilder
    if (-not $Title) { $Title = '# Qwen4-35B-A3B tuning results (llama.cpp ' + $LlamaBuild + ', CUDA 13.5)' }
    if ($Append) { [void]$sb.AppendLine('') }
    [void]$sb.AppendLine($Title)
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine(('- Date: {0}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm')))
    [void]$sb.AppendLine(('- Model: {0}' -f $Model))
    [void]$sb.AppendLine(('- Context: {0} tokens' -f $ContextSize))
    if ($Gpu) { [void]$sb.AppendLine(('- GPU: {0}, driver {1}, {2} MiB; {3} MiB in use before loading' -f $Gpu.Name, $Gpu.Driver, $Gpu.TotalMiB, $BaselineUsed)) }
    [void]$sb.AppendLine(('- VRAM headroom required: {0} MiB' -f $VramMarginMiB))
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('| Config | Prompt tok/s | Gen tok/s | VRAM used MiB | VRAM free MiB | RAM free MiB | Score | Note |')
    [void]$sb.AppendLine('|---|---:|---:|---:|---:|---:|---:|---|')
    foreach ($r in $script:Results) {
        $note = ''
        if (-not $r.Ok) { $note = 'failed: ' + ($r.Error -replace '\|', '/') }
        elseif (-not $r.Eligible) { $note = 'too little VRAM/RAM headroom' }
        if ($Best -and $r.Id -eq $Best.Id) { $note = 'CHOSEN' }
        if ($null -ne $r.DraftRate) { $note = ($note + ' MTP acceptance ' + $r.DraftRate).Trim() }
        if ($note.Length -gt 160) { $note = $note.Substring(0, 160) + '...' }
        $rf = ''
        if ($r.RamFree -ge 0) { $rf = [string]$r.RamFree }
        [void]$sb.AppendLine(('| {0} | {1} | {2} | {3} | {4} | {5} | {6} | {7} |' -f $r.Label, $r.PP, $r.TG, $r.VramUsed, $r.VramFree, $rf, $r.Score, $note))
    }
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('Score = 1000 / (seconds for a 4000-token prompt + 800 generated tokens). Higher is better.')
    if ($Best) {
        [void]$sb.AppendLine('')
        [void]$sb.AppendLine('Chosen llama-server arguments:')
        [void]$sb.AppendLine('')
        [void]$sb.AppendLine('```')
        [void]$sb.AppendLine((ConvertTo-ArgString $Best.Args))
        [void]$sb.AppendLine('```')
    }
    $enc = New-Object System.Text.UTF8Encoding -ArgumentList $false
    if ($Append -and (Test-Path $script:ResultsPath)) { [System.IO.File]::AppendAllText($script:ResultsPath, $sb.ToString(), $enc) }
    else { [System.IO.File]::WriteAllText($script:ResultsPath, $sb.ToString(), $enc) }
    Write-Ok ('Wrote {0}' -f $script:ResultsPath)
}

function Install-StartupShortcutFile {
    if (-not $script:IsWin) { return }
    $startup = [Environment]::GetFolderPath('Startup')
    $lnk = Join-Path $startup 'Qwen4.lnk'
    # older versions named it after llama-server, though it starts the default engine
    $old = Join-Path $startup 'Qwen4 llama-server.lnk'
    if (Test-Path $old) { Remove-Item $old -Force -ErrorAction SilentlyContinue }
    $sh = New-Object -ComObject WScript.Shell
    $s = $sh.CreateShortcut($lnk)
    $s.TargetPath = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $s.Arguments = ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -Mode Run' -f $PSCommandPath)
    $s.WorkingDirectory = $script:Here
    $s.WindowStyle = 7
    $s.Description = 'Start Qwen4 with the default engine (Strata or llama.cpp) and the saved settings'
    $s.Save()
    Write-Ok ('Startup shortcut created: {0}' -f $lnk)
}

function Stop-DockerRunner {
    # Best effort: make sure Docker Model Runner is not holding VRAM.
    try { [void](Invoke-Api -Method POST -Url 'http://localhost:12434/engines/unload' -Body ([ordered]@{ all = $true }) -TimeoutSec 20 -Attempts 1) } catch { }
}

# ----------------------------------------------------------------------------- modes

# Every final start (Run, and the end of Tune / Optimize / Refine) goes through here, so the
# running server always matches the saved config: agent tools, API key and tools folder included.
function Start-ConfiguredServer {
    param([string[]]$ServerArgs, $Cfg)
    $agentArgs = @(Get-AgentArgs $Cfg)
    $wd = ''
    $a = @($ServerArgs)
    if ($agentArgs.Count -gt 0) { $wd = Get-ToolsDir $Cfg; $a = $a + $agentArgs }
    $s = Start-LlamaServer -ServerArgs $a -TimeoutSec 900 -Visible -WorkDir $wd
    $s | Add-Member -NotePropertyName AgentOn -NotePropertyValue ($agentArgs.Count -gt 0) -Force
    $s | Add-Member -NotePropertyName WorkDir -NotePropertyValue $wd -Force
    return $s
}

function Write-AgentHint($S) {
    if (-not $S.AgentOn) { return }
    Write-Ok ('Agent tools ON: the web chat can read/write files and run commands (working folder {0}).' -f $S.WorkDir)
    Write-Host ('  API key required (chat page: Settings > API key; other apps: Authorization: Bearer <key>): {0}' -f $script:ApiKey) -ForegroundColor Yellow
    Write-Host ('  Stored in {0}; delete that file to make a new key at the next start.' -f $script:ApiKeyFile)
}

function Invoke-Tune {
    Write-Step 'Preparing llama.cpp'
    if (-not (Install-LlamaCpp)) { return 1 }
    $model = Find-Model
    if (-not $model) { Write-Fail 'Qwen4-35B-A3B GGUF not found in Docker''s model store (~\.docker\models). Pass -ModelPath.'; return 1 }
    Write-Log ('Model: {0}' -f $model)
    if ($script:IsWin) { $script:Mmproj = Find-Mmproj $model }
    if ($script:Mmproj) { Write-Log ('Vision projector: {0} (kept on the CPU)' -f $script:Mmproj) }
    $gpu = Get-GpuInfo
    if ($gpu) { Write-Log ('GPU: {0}, driver {1}, {2}/{3} MiB used' -f $gpu.Name, $gpu.Driver, $gpu.UsedMiB, $gpu.TotalMiB) }
    else { Write-Warn2 'nvidia-smi not found: VRAM headroom cannot be measured.' }

    Stop-DockerRunner
    Stop-LlamaServer
    $base = Get-GpuInfo
    $baselineUsed = 0
    if ($base) { $baselineUsed = $base.UsedMiB; Write-Log ('VRAM in use before loading: {0} MiB of {1} MiB' -f $base.UsedMiB, $base.TotalMiB) }

    # 1) safe first load (q8_0 KV, fall back to f16)
    $kv = 'q8_0'
    $n = $StartCpuMoe
    $r = Test-Candidate -Model $model -NCpuMoe $n -Kv $kv
    while (-not $r.Ok -and $r.Error -match '(out of memory|cudaMalloc|failed to allocate)' -and $n -lt 40) {
        $n = [Math]::Min(40, $n + 4)
        $r = Test-Candidate -Model $model -NCpuMoe $n -Kv $kv
    }
    if (-not $r.Ok) {
        $kv = 'f16'; $n = [Math]::Min(40, $n + 2)
        $r = Test-Candidate -Model $model -NCpuMoe $n -Kv $kv
        if (-not $r.Ok) { Write-Fail 'The model does not start even with a conservative split. See llama-server.log.'; Write-ResultsFile -Best $null -Gpu $base -BaselineUsed $baselineUsed -Model $model; return 1 }
    }
    while (-not $r.Eligible -and $n -lt 40) { $n = [Math]::Min(40, $n + 4); $r = Test-Candidate -Model $model -NCpuMoe $n -Kv $kv }
    if (-not $r.Eligible) { Write-Fail 'Not enough VRAM headroom even with all experts in RAM. Lower -ContextSize.'; return 1 }

    # 2) move expert layers to the GPU in steps of 3, then refine one at a time
    $bestTg = $r.TG; $lastGood = $n; $firstBad = -1; $n -= 3
    while ($n -ge 0) {
        $r = Test-Candidate -Model $model -NCpuMoe $n -Kv $kv
        if (-not $r.Eligible -or $r.TG -lt 0.93 * $bestTg) { $firstBad = $n; break }
        $lastGood = $n; if ($r.TG -gt $bestTg) { $bestTg = $r.TG }; $n -= 3
    }
    if ($firstBad -ge 0) {
        for ($m = $lastGood - 1; $m -gt $firstBad; $m--) {
            $r = Test-Candidate -Model $model -NCpuMoe $m -Kv $kv
            if (-not $r.Eligible -or $r.TG -lt 0.93 * $bestTg) { break }
            $lastGood = $m; if ($r.TG -gt $bestTg) { $bestTg = $r.TG }
        }
    }
    $bestN = $lastGood
    $b = Get-Best
    Write-Ok ('Best plain split: --n-cpu-moe {0} ({1} tok/s generation)' -f $b.NCpuMoe, $b.TG)

    # 3) MTP speculative decoding (costs VRAM, so 2 more expert layers go to RAM)
    if (-not $SkipMtp) {
        foreach ($d in @(1, 2)) {
            $m = [Math]::Min(40, $bestN + 2)
            $r = Test-Candidate -Model $model -NCpuMoe $m -Kv $kv -Mtp $d
            if (-not $r.Ok -and $r.Error -match '(MTP|mtp|spec|draft)') { Write-Warn2 'MTP is not available; skipping.'; break }
            if ($r.Ok -and -not $r.Eligible -and $m -lt 40) { $r = Test-Candidate -Model $model -NCpuMoe ($m + 1) -Kv $kv -Mtp $d }
            elseif ($r.Eligible -and $r.VramFree -ge ($VramMarginMiB + 450) -and $m -gt 0) { $r = Test-Candidate -Model $model -NCpuMoe ($m - 1) -Kv $kv -Mtp $d }
        }
    }

    # 4) bigger micro-batch for faster prompt processing
    if (-not $SkipUbatch) {
        $b = Get-Best; $m = $b.NCpuMoe; $tries = 0
        $r = Test-Candidate -Model $model -NCpuMoe $m -Kv $b.Kv -Ubatch 2048 -Mtp $b.Mtp
        while ($r.Ok -and -not $r.Eligible -and $m -lt 40 -and $tries -lt 2) { $m++; $tries++; $r = Test-Candidate -Model $model -NCpuMoe $m -Kv $b.Kv -Ubatch 2048 -Mtp $b.Mtp }
    }

    # 5) GPU cache for hot experts: trade static expert layers for a dynamic cache
    if (-not $SkipCache) {
        $b = Get-Best
        foreach ($k in @(2, 4, 6)) {
            $m = [Math]::Min(40, $b.NCpuMoe + $k)
            $cache = [int]($k * 450)
            $r = Test-Candidate -Model $model -NCpuMoe $m -Kv $b.Kv -Ubatch $b.Ubatch -Mtp $b.Mtp -CacheMiB $cache
            if (-not $r.Ok -and $r.Error -match '(moe-cache|moe_cache|invalid argument)') { Write-Warn2 'The expert cache is not available in this build; skipping.'; break }
        }
    }

    $best = Get-Best
    Write-Step ('Winner: {0} -> {1} tok/s generation, {2} tok/s prompt, {3}/{4} MiB VRAM' -f $best.Label, $best.TG, $best.PP, $best.VramUsed, $best.VramTotal)
    Save-TunedConfig -Best $best -Model $model -Gpu $base
    Write-ResultsFile -Best $best -Gpu $base -BaselineUsed $baselineUsed -Model $model

    Write-Step 'Starting the server with the winning config'
    $s = Start-ConfiguredServer -ServerArgs $best.Args -Cfg (Read-TunedConfig)
    if (-not $s.Ok) { Write-Fail ('Server failed to start: ' + $s.Error); return 1 }
    $script:ServerProc = $null   # leave it running after this script exits
    Write-AgentHint $s
    if ($InstallStartupShortcut) { Install-StartupShortcutFile }
    Write-Host ''
    Write-Host ('Ready. Chat UI: http://127.0.0.1:{0}   OpenAI API: http://127.0.0.1:{0}/v1   model: {1}' -f $Port, $Alias) -ForegroundColor Green
    Write-Host 'After a reboot, run Start-Qwen4.cmd. Stop-Qwen4.cmd stops the server.' -ForegroundColor Green
    return 0
}

function Get-ArgValue([string[]]$List, [string]$Name, [string]$Default = '') {
    $i = [Array]::IndexOf($List, $Name)
    if ($i -ge 0 -and $i + 1 -lt $List.Count) { return $List[$i + 1] }
    return $Default
}

function Get-PromptCacheDir {
    if ($PromptCacheDir) { return $PromptCacheDir }
    $here = $script:Here
    $hereDrive = ''
    if ($here -match '^([A-Za-z]):') { $hereDrive = $Matches[1] }
    $c = Get-DriveMedia 'C'
    $h = 'unknown'
    if ($hereDrive) { $h = Get-DriveMedia $hereDrive }
    Write-Log ('Drives: C: = {0}; {1}: = {2}' -f $c, $hereDrive, $h)
    if ($h -match 'SSD' -or $h -match 'NVMe') { return (Join-Path $here 'prompt-cache') }
    if (($c -match 'SSD' -or $c -match 'NVMe') -and $env:LOCALAPPDATA) { return (Join-Path $env:LOCALAPPDATA 'qwen4-prompt-cache') }
    return (Join-Path $here 'prompt-cache')
}

function Invoke-Optimize {
    $cfg = Read-TunedConfig
    if (-not $cfg) { Write-Fail 'No qwen4-llama-config.json yet. Run Tune-Qwen4.cmd first.'; return 1 }
    if ($cfg.serverExe -and (Test-Path ([string]$cfg.serverExe))) { $script:ServerExe = [string]$cfg.serverExe }
    if (-not (Test-Path $script:ServerExe)) { Write-Fail 'llama-server.exe not found. Run Tune-Qwen4.cmd first.'; return 1 }
    $base = @($cfg.serverArgs | ForEach-Object { [string]$_ })
    $model = Get-ArgValue $base '-m'
    if (-not $model -or -not (Test-Path $model)) { $model = Find-Model }
    if (-not $model) { Write-Fail 'Model file not found.'; return 1 }
    $mm = Get-ArgValue $base '--mmproj'
    if ($mm -and (Test-Path $mm)) { $script:Mmproj = $mm }
    if ($cfg.contextSize -and -not $script:Bound.ContainsKey('ContextSize')) { Set-Variable -Name ContextSize -Value ([int]$cfg.contextSize) -Scope Script }
    $n = [int](Get-ArgValue $base '--n-cpu-moe' '32')
    $kv = Get-ArgValue $base '-ctk' 'f16'
    $ub = [int](Get-ArgValue $base '-ub' '0')
    $mtp = 0
    if ($base -contains '--spec-type') { $mtp = [int](Get-ArgValue $base '--spec-draft-n-max' '1') }
    $cache = [int](Get-ArgValue $base '--moe-cache-mib' '0')
    Write-Log ('Starting point: {0}' -f $cfg.result.label)
    $ram0 = Get-RamInfo
    if ($ram0) { Write-Log ('RAM: {0} MiB free of {1} MiB' -f $ram0.FreeMiB, $ram0.TotalMiB) }

    Stop-DockerRunner
    Stop-LlamaServer
    $gpu0 = Get-GpuInfo
    $baselineUsed = 0
    if ($gpu0) { $baselineUsed = $gpu0.UsedMiB }

    # 1) load modes: mmap (current) vs loading the CPU experts into RAM, which lets llama.cpp
    #    repack them for faster CPU matmuls; the n-gram table stays lazy on the SSD either way
    $variants = @(
        @{ Name = 'mmap (current)'; Extra = @() },
        @{ Name = 'load-mode none'; Extra = @('--load-mode', 'none') },
        @{ Name = 'load-mode dio'; Extra = @('--load-mode', 'dio') },
        @{ Name = 'load-mode none, no pinned host buffer'; Extra = @('--load-mode', 'none', '--no-host') }
    )
    foreach ($v in $variants) {
        $r = Test-Candidate -Model $model -NCpuMoe $n -Kv $kv -Ubatch $ub -Mtp $mtp -CacheMiB $cache -Extra $v.Extra
    }
    $best = Get-Best
    if (-not $best) {
        Write-Fail 'No variant ran with enough headroom; keeping the old config.'
        $s = Start-ConfiguredServer -ServerArgs $base -Cfg $cfg
        if ($s.Ok) { $script:ServerProc = $null; Write-Ok 'Server restarted with the old config.'; Write-AgentHint $s }
        else { Write-Fail ('Server failed to start with the old config: ' + $s.Error) }
        return 1
    }
    $bestExtra = @()
    $i = [Array]::IndexOf(@($best.Args), '--load-mode')
    if ($i -ge 0) { $bestExtra = @($best.Args)[$i..(@($best.Args).Count - 1)] }

    # 2) with the winning load mode, re-check the expert cache size and one more layer on the GPU
    if ($bestExtra.Count -gt 0) {
        foreach ($c in @(($cache + 900), [Math]::Max(0, $cache - 900))) {
            if ($c -eq $cache) { continue }
            $m = $n + [int](($c - $cache) / 450)
            if ($m -lt 0 -or $m -gt 40) { continue }
            $r = Test-Candidate -Model $model -NCpuMoe $m -Kv $kv -Ubatch $ub -Mtp $mtp -CacheMiB $c -Extra $bestExtra
        }
        $best = Get-Best
    }

    # 3) SSD prompt cache: prompts pushed out of the RAM cache go to disk and come back without
    #    re-processing, also after a restart
    $dir = Get-PromptCacheDir
    try { if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null } } catch { }
    $final = @($best.Args)
    if (Test-Path $dir) {
        $final = $final + @('--cache-disk', $dir, '--cache-disk-max-size', [string]$PromptCacheMaxMiB)
        Write-Ok ('SSD prompt cache: {0} (max {1} MiB)' -f $dir, $PromptCacheMaxMiB)
    }
    else { Write-Warn2 ('Could not create the prompt cache folder {0}; skipping it.' -f $dir) }

    Write-Step ('Winner: {0} -> {1} tok/s generation, {2} tok/s prompt' -f $best.Label, $best.TG, $best.PP)
    Save-TunedConfig -Best $best -Model $model -Gpu $gpu0 -FinalArgs $final
    Write-ResultsFile -Best $best -Gpu $gpu0 -BaselineUsed $baselineUsed -Model $model -Title ('## Load-mode and SSD optimization ({0})' -f (Get-Date).ToString('yyyy-MM-dd HH:mm')) -Append

    Write-Step 'Starting the server with the optimized config'
    $s = Start-ConfiguredServer -ServerArgs $final -Cfg (Read-TunedConfig)
    if (-not $s.Ok) {
        # the saved config drops the prompt cache too, so the running server still matches it
        Write-Fail ('Server failed to start with the prompt cache: ' + $s.Error)
        Save-TunedConfig -Best $best -Model $model -Gpu $gpu0
        $s = Start-ConfiguredServer -ServerArgs @($best.Args) -Cfg (Read-TunedConfig)
        if (-not $s.Ok) { Write-Fail ('Server failed to start: ' + $s.Error); return 1 }
    }
    $script:ServerProc = $null
    Write-AgentHint $s
    Write-Host ''
    Write-Host ('Ready on http://127.0.0.1:{0} ({1} tok/s generation in the benchmark)' -f $Port, $best.TG) -ForegroundColor Green
    return 0
}

function Invoke-Run {
    $cfg = Read-TunedConfig
    if (-not $cfg) { Write-Fail 'No qwen4-llama-config.json yet. Run Tune-Qwen4.cmd first.'; return 1 }
    if ((Get-DefaultEngine $cfg) -eq 'strata') {
        $rc = Start-StrataServer
        if ($InstallStartupShortcut -and $rc -eq 0) { Install-StartupShortcutFile }
        return $rc
    }
    if ($cfg.serverExe -and (Test-Path ([string]$cfg.serverExe))) { $script:ServerExe = [string]$cfg.serverExe }
    if (-not (Test-Path $script:ServerExe)) { Write-Fail ('llama-server.exe not found: {0}. Run Tune-Qwen4.cmd.' -f $script:ServerExe); return 1 }
    $argsList = @($cfg.serverArgs | ForEach-Object { [string]$_ })
    $i = [Array]::IndexOf($argsList, '-m')
    if ($i -ge 0 -and -not (Test-Path $argsList[$i + 1])) {
        $model = Find-Model
        if (-not $model) { Write-Fail 'The model file has moved and could not be found.'; return 1 }
        $argsList[$i + 1] = $model
    }
    if (-not $script:Bound.ContainsKey('Port') -and $cfg.port) { $script:PortFromCfg = [int]$cfg.port; Set-Variable -Name Port -Value ([int]$cfg.port) -Scope Script }
    Stop-DockerRunner
    Write-Step 'Starting llama-server with the tuned config'
    $s = Start-ConfiguredServer -ServerArgs $argsList -Cfg $cfg
    if (-not $s.Ok) { Write-Fail ('Server failed to start: ' + $s.Error); return 1 }
    $script:ServerProc = $null
    $gpu = Get-GpuInfo
    $vr = ''
    if ($gpu) { $vr = (' | VRAM {0}/{1} MiB' -f $gpu.UsedMiB, $gpu.TotalMiB) }
    Write-Ok ('Qwen4 ready in {0}s on http://127.0.0.1:{1}{2}' -f $s.LoadSec, $Port, $vr)
    Write-AgentHint $s
    if ($InstallStartupShortcut) { Install-StartupShortcutFile }
    return 0
}

function Invoke-Refine {
    # Fine-tuning on top of the saved config: CPU threads, thread placement and priority, the
    # expert-cache miss policy, MTP and a bigger micro-batch. Each candidate is measured 3 times;
    # the baseline is measured at the start and at the end to see the noise. A change is kept
    # only if it beats the baseline by more than the noise (at least 2%).
    $cfg = Read-TunedConfig
    if (-not $cfg) { Write-Fail 'No qwen4-llama-config.json yet. Run Tune-Qwen4.cmd first.'; return 1 }
    if ($cfg.serverExe -and (Test-Path ([string]$cfg.serverExe))) { $script:ServerExe = [string]$cfg.serverExe }
    if (-not (Test-Path $script:ServerExe)) { Write-Fail 'llama-server.exe not found. Run Tune-Qwen4.cmd first.'; return 1 }
    $base = @($cfg.serverArgs | ForEach-Object { [string]$_ })
    $model = Get-ArgValue $base '-m'
    if (-not $model -or -not (Test-Path $model)) { $model = Find-Model }
    if (-not $model) { Write-Fail 'Model file not found.'; return 1 }
    $mm = Get-ArgValue $base '--mmproj'
    if ($mm -and (Test-Path $mm)) { $script:Mmproj = $mm }
    if ($cfg.contextSize -and -not $script:Bound.ContainsKey('ContextSize')) { Set-Variable -Name ContextSize -Value ([int]$cfg.contextSize) -Scope Script }
    $n = [int](Get-ArgValue $base '--n-cpu-moe' '32')
    $kv = Get-ArgValue $base '-ctk' 'f16'
    $ub = [int](Get-ArgValue $base '-ub' '0')
    $mtp = 0
    if ($base -contains '--spec-type') { $mtp = [int](Get-ArgValue $base '--spec-draft-n-max' '1') }
    $cache = [int](Get-ArgValue $base '--moe-cache-mib' '0')
    $load = @()
    $lm = Get-ArgValue $base '--load-mode'
    if ($lm) { $load = @('--load-mode', $lm) }
    # keep any refinement flags that are already in the config (from an earlier Refine)
    $keep = @()
    foreach ($f in @('-t', '-C', '--cpu-strict', '--prio', '--moe-cache-cpu-share', '--poll')) {
        $v = Get-ArgValue $base $f
        if ($v) { $keep += @($f, $v) }
    }
    $diskDir = Get-ArgValue $base '--cache-disk'
    $diskMax = Get-ArgValue $base '--cache-disk-max-size' ([string]$PromptCacheMaxMiB)
    Write-Log ('Starting point: {0}' -f $cfg.result.label)

    Stop-DockerRunner
    Stop-LlamaServer
    $gpu0 = Get-GpuInfo
    $baselineUsed = 0
    if ($gpu0) { $baselineUsed = $gpu0.UsedMiB; Write-Log ('VRAM in use by other programs: {0} MiB of {1} MiB' -f $gpu0.UsedMiB, $gpu0.TotalMiB) }
    $ram0 = Get-RamInfo
    if ($ram0) { Write-Log ('RAM: {0} MiB free of {1} MiB' -f $ram0.FreeMiB, $ram0.TotalMiB) }

    $test = {
        param([string]$Group, [int]$N, [int]$C, [int]$U, [int]$M, [string[]]$X)
        $opts = @($keep) + @($X)
        $r = Test-Candidate -Model $model -NCpuMoe $N -Kv $kv -Ubatch $U -Mtp $M -CacheMiB $C -Extra (@($load) + $opts) -Runs 3 -GenTokens 256
        $r | Add-Member -NotePropertyName Group -NotePropertyValue $Group -Force
        $r | Add-Member -NotePropertyName Opts -NotePropertyValue @($X) -Force
        return $r
    }

    $b1 = & $test 'base' $n $cache $ub $mtp @()
    if (-not $b1.Ok) {
        Write-Fail ('The saved config does not run: {0}' -f $b1.Error)
        return (Invoke-Run)
    }
    # VRAM rule: a candidate needs -VramMarginMiB (500 MiB) free, the same as in Tune. Only when
    # the current config itself leaves less than that (other programs use VRAM too) is the floor
    # lowered to what the current config leaves, minus 64 MiB of measuring noise, so a candidate
    # can still win. It is never stricter than the margin.
    $script:VramFloor = [Math]::Min($VramMarginMiB, $b1.VramFree - 64)
    if ($b1.VramFree -lt $VramMarginMiB) {
        Write-Warn2 ('Only {0} MiB VRAM free with the current config (other programs use VRAM too). Candidates may not use more than that.' -f $b1.VramFree)
    }
    $b1.Eligible = $true

    $cands = New-Object System.Collections.ArrayList
    if (-not (Get-ArgValue $keep '-t')) {
        foreach ($t in @('6', '7', '16')) { [void]$cands.Add(@{ G = 'threads'; N = $n; C = $cache; U = $ub; M = $mtp; X = @('-t', $t) }) }
        # one thread per physical core (Windows numbers SMT siblings 2k and 2k+1)
        [void]$cands.Add(@{ G = 'threads'; N = $n; C = $cache; U = $ub; M = $mtp; X = @('-t', '8', '-C', '0x5555', '--cpu-strict', '1') })
    }
    if (-not (Get-ArgValue $keep '--prio')) { [void]$cands.Add(@{ G = 'prio'; N = $n; C = $cache; U = $ub; M = $mtp; X = @('--prio', '2') }) }
    if (-not (Get-ArgValue $keep '--poll')) { [void]$cands.Add(@{ G = 'poll'; N = $n; C = $cache; U = $ub; M = $mtp; X = @('--poll', '100') }) }
    if ($cache -gt 0 -and -not (Get-ArgValue $keep '--moe-cache-cpu-share')) {
        foreach ($sh in @('0.5', '1')) { [void]$cands.Add(@{ G = 'share'; N = $n; C = $cache; U = $ub; M = $mtp; X = @('--moe-cache-cpu-share', $sh) }) }
    }
    if ($mtp -eq 0) {
        # MTP needs VRAM for its own layer: pay with a smaller expert cache or 2 more layers on the CPU
        [void]$cands.Add(@{ G = 'layout'; N = $n; C = [Math]::Max(0, $cache - 900); U = $ub; M = 1; X = @() })
        [void]$cands.Add(@{ G = 'layout'; N = [Math]::Min(40, $n + 2); C = $cache; U = $ub; M = 1; X = @() })
    }
    if ($ub -gt 0 -and $ub -lt 4096) { [void]$cands.Add(@{ G = 'layout'; N = $n; C = [Math]::Max(0, $cache - 900); U = 4096; M = $mtp; X = @() }) }
    $i = 0
    foreach ($c in $cands) {
        $i++
        Write-Log ('Candidate {0} of {1}' -f $i, $cands.Count) 'White'
        [void](& $test $c.G $c.N $c.C $c.U $c.M $c.X)
    }
    $b2 = & $test 'base' $n $cache $ub $mtp @()
    # the second baseline is the current config measured again (for the noise estimate), so it is
    # always allowed, even if VRAM use moved a little between the two runs
    if ($b2.Ok) { $b2.Eligible = $true }

    $bases = @($script:Results | Where-Object { $_.Group -eq 'base' -and $_.Ok })
    $baseScore = ($bases | Measure-Object -Property Score -Average).Average
    $baseTg = ($bases | Measure-Object -Property TG -Average).Average
    $noise = 0.0
    if ($bases.Count -ge 2) { $noise = [Math]::Abs($bases[0].Score - $bases[1].Score) / $baseScore }
    $need = [Math]::Max(0.02, $noise)
    Write-Log ('Baseline: score {0:N2}, generation {1:N1} tok/s, run-to-run noise {2:P1}; a change must gain more than {3:P1}' -f $baseScore, $baseTg, $noise, $need) 'White'

    # best candidate per group, if it clearly beats the baseline
    $winners = @{}
    foreach ($g in @('threads', 'prio', 'poll', 'share', 'layout')) {
        $w = @($script:Results | Where-Object { $_.Group -eq $g -and $_.Eligible -and $_.Score -gt $baseScore * (1 + $need) } | Sort-Object -Property Score -Descending | Select-Object -First 1)
        if ($w.Count -gt 0) { $winners[$g] = $w[0]; Write-Ok ('Gain from {0}: {1} (score {2}, gen {3} tok/s)' -f $g, $w[0].Label, $w[0].Score, $w[0].TG) }
    }
    if ($winners.Count -ge 2) {
        $lay = @{ N = $n; C = $cache; U = $ub; M = $mtp }
        if ($winners.ContainsKey('layout')) { $l = $winners['layout']; $lay = @{ N = $l.NCpuMoe; C = $l.CacheMiB; U = $l.Ubatch; M = $l.Mtp } }
        $x = @()
        foreach ($g in @('threads', 'prio', 'poll', 'share')) { if ($winners.ContainsKey($g)) { $x += @($winners[$g].Opts) } }
        Write-Log 'Combining the winning options' 'White'
        [void](& $test 'combo' $lay.N $lay.C $lay.U $lay.M $x)
    }

    $best = @($script:Results | Where-Object { $_.Eligible -and $_.Group -ne 'base' -and $_.Score -gt $baseScore * (1 + $need) } | Sort-Object -Property Score -Descending | Select-Object -First 1)
    if ($best.Count -gt 0) { $best = $best[0] }
    else {
        $best = $b1
        if ($b2.Ok -and $b2.Score -gt $b1.Score) { $best = $b2 }
        Write-Ok 'Nothing beat the current config by more than the noise; keeping it.'
    }

    $final = @($best.Args)
    if ($diskDir) { $final = $final + @('--cache-disk', $diskDir, '--cache-disk-max-size', $diskMax) }
    Write-Step ('Winner: {0} -> {1} tok/s generation, {2} tok/s prompt' -f $best.Label, $best.TG, $best.PP)
    Save-TunedConfig -Best $best -Model $model -Gpu $gpu0 -FinalArgs $final
    Write-ResultsFile -Best $best -Gpu $gpu0 -BaselineUsed $baselineUsed -Model $model -Title ('## Refine: threads, priority, MTP, micro-batch ({0}; 3 runs each, 256 tokens)' -f (Get-Date).ToString('yyyy-MM-dd HH:mm')) -Append
    return (Invoke-Run)
}

function Invoke-Stop {
    Stop-LlamaServer
    Stop-StrataServer
    Write-Ok 'Qwen4 stopped (llama-server and Strata).'
    return 0
}

function Get-Metric([string]$Text, [string]$Name) {
    $m = [regex]::Match($Text, '(?m)^llamacpp:' + [regex]::Escape($Name) + ' ([0-9.eE+-]+)')
    if ($m.Success) { return [double]::Parse($m.Groups[1].Value, [System.Globalization.CultureInfo]::InvariantCulture) }
    return $null
}

function Show-Status {
    $cfg0 = Read-TunedConfig
    Write-Host ('Engine  : default {0}' -f (Get-DefaultEngine $cfg0))
    if (Test-Path $script:StrataCmd) {
        if (Test-StrataUp) { Write-Host ('Strata  : running, OpenAI API http://127.0.0.1:{0}/v1, Anthropic API http://127.0.0.1:{0}' -f $script:StrataPort) }
        else { Write-Host ('Strata  : not running (port {0})' -f $script:StrataPort) }
    }
    $h = Invoke-Api -Url ((Get-BaseUrl) + '/health') -TimeoutSec 5 -Attempts 1
    if ($h.Ok) { Write-Host ('llama   : running on http://127.0.0.1:{0}' -f $Port) } else { Write-Host ('llama   : not running on port {0}' -f $Port) }
    $gpu = Get-GpuInfo
    if ($gpu) { Write-Host ('GPU     : {0} (driver {1}) {2}/{3} MiB used' -f $gpu.Name, $gpu.Driver, $gpu.UsedMiB, $gpu.TotalMiB) }
    $ram = Get-RamInfo
    if ($ram) { Write-Host ('RAM     : {0} MiB free of {1} MiB' -f $ram.FreeMiB, $ram.TotalMiB) }
    $cfg = Read-TunedConfig
    if ($cfg) { Write-Host ('Tuned   : {0} | {1} | {2} tok/s generation' -f $cfg.tunedAt, $cfg.result.label, $cfg.result.genTokPerS) }
    if ($cfg) {
        if (@(Get-AgentArgs $cfg).Count -gt 0) { Write-Host ('Agent   : tools ON (files + shell), working folder {0}, API key in {1}' -f (Get-ToolsDir $cfg), $script:ApiKeyFile) }
        else { Write-Host 'Agent   : tools off (Agent-On-Qwen4.cmd turns them on)' }
    }
    $dir = $null
    if ($cfg) { $dir = Get-ArgValue @($cfg.serverArgs | ForEach-Object { [string]$_ }) '--cache-disk' }
    if ($dir) {
        $line = 'SSD cache: {0}' -f $dir
        if ($h.Ok) {
            $mt = Invoke-Api -Url ((Get-BaseUrl) + '/metrics') -TimeoutSec 5 -Attempts 1
            $files = $null
            if ($mt.Ok) { $files = Get-Metric $mt.Text 'prompt_cache_disk_files' }
            if ($null -ne $files) {
                $mib = [Math]::Round([double](Get-Metric $mt.Text 'prompt_cache_disk_bytes') / 1048576)
                $line += (' | {0} files, {1} MiB | {2} prompts loaded from disk, {3} saved since the server started' -f $files, $mib, (Get-Metric $mt.Text 'prompt_cache_disk_loads_total'), (Get-Metric $mt.Text 'prompt_cache_disk_saves_total'))
            }
        }
        Write-Host $line
    }
}

# ----------------------------------------------------------------------------- main

# Use the port saved in the config for every mode (Status, Stop, Optimize, ...), unless -Port is given.
if (-not $script:Bound.ContainsKey('Port')) {
    $cfgPort = Read-TunedConfig
    if ($cfgPort -and (Get-Prop $cfgPort 'port')) { $Port = [int](Get-Prop $cfgPort 'port') }
}
Write-Log ('Qwen4-Llama {0} | ctx {1} | port {2}' -f $Mode, $ContextSize, $Port) 'White'
$code = 1
try {
    switch ($Mode) {
        'Tune'     { $code = @(Invoke-Tune)[-1] }
        'Optimize' { $code = @(Invoke-Optimize)[-1] }
        'Refine' { $code = @(Invoke-Refine)[-1] }
        { $_ -eq 'AgentOn' -or $_ -eq 'AgentOff' } {
            if (Set-AgentTools ($Mode -eq 'AgentOn')) {
                # the agent tools belong to llama.cpp's web chat; with Strata as the engine, only save the choice
                if ((Get-DefaultEngine (Read-TunedConfig)) -eq 'strata') {
                    Write-Warn2 'The default engine is Strata, which has no web chat tools. The setting is saved and applies when llama.cpp runs (Start-Llama.cmd).'
                    $code = 0
                }
                else { $code = @(Invoke-Run)[-1] }
            }
        }
        'EngineStrata' { if (Set-DefaultEngine 'strata') { $code = @(Invoke-Run)[-1] } }
        'EngineLlama' { if (Set-DefaultEngine 'llama') { $code = @(Invoke-Run)[-1] } }
        'Run'    { $code = @(Invoke-Run)[-1] }
        'Stop'   { $code = @(Invoke-Stop)[-1] }
        'Status' { Show-Status; $code = 0 }
    }
    if ($code -isnot [int]) { $code = 1 }
}
catch {
    Write-Fail $_.Exception.Message
    if ($Mode -eq 'Tune') { Stop-LlamaServer }
    if ($Mode -eq 'Refine') { try { Write-Log 'Restarting the server with the saved config.'; [void](Invoke-Run) } catch { Stop-LlamaServer } }
    $code = 1
}
finally { $script:Http.Dispose() }
exit $code
