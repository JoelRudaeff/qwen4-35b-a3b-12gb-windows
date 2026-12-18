<#
.SYNOPSIS
    Measure prompt and generation speed of any OpenAI-compatible server the same way
    (llama.cpp on :8080, Strata on :8081, ...). Client-side timing from the stream:
      prompt tok/s     = prompt_tokens / time to first streamed token
      generation tok/s = (completion_tokens - 1) / (time of last token - time of first token)
.EXAMPLE
    powershell -File Bench-OpenAI.ps1 -Port 8081 -Runs 3
#>
param(
    [int]$Port = 8080,
    [string]$Model = '',
    [int]$Runs = 3,
    [int]$MaxTokens = 512,
    [string]$ApiKey = '',
    [string]$Effort = 'none',
    [string]$Label = ''
)
$ErrorActionPreference = 'Stop'
# API key: -ApiKey, else $env:QWEN4_API_KEY, else (port 8080) the llama.cpp key Qwen4-Llama.ps1 made
if (-not $ApiKey) { $ApiKey = [string]$env:QWEN4_API_KEY }
$keyFile = $(if ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA 'qwen4\llama-api-key.txt' } else { '' })
if (-not $ApiKey -and $Port -eq 8080 -and $keyFile -and (Test-Path $keyFile)) { $ApiKey = (@(Get-Content $keyFile | Where-Object { $_ -and -not $_.StartsWith('#') })[0]).Trim() }
Add-Type -AssemblyName System.Net.Http
$http = New-Object System.Net.Http.HttpClient
$http.Timeout = [TimeSpan]::FromMinutes(15)
if ($ApiKey) { $http.DefaultRequestHeaders.Authorization = New-Object System.Net.Http.Headers.AuthenticationHeaderValue -ArgumentList 'Bearer', $ApiKey }
$base = 'http://127.0.0.1:{0}' -f $Port

if (-not $Model) {
    try { $Model = ((ConvertFrom-Json $http.GetStringAsync("$base/v1/models").Result).data | Select-Object -First 1).id } catch { $Model = 'default' }
}

# same design-notes prompt as Qwen4-Llama.ps1 (about 3,200 tokens)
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
    [void]$sb.AppendLine(($fmt -f ($i + 1), $a, $b, $c, (50 + 10 * $i), (5 + $i), (800 + 150 * $i), (120 + 5 * $i)))
}
[void]$sb.AppendLine('Write a detailed technical review of this platform: risks, bottlenecks and concrete improvements for each service.')
$prompt = $sb.ToString()

$all = @()
for ($r = 0; $r -le $Runs; $r++) {
    # run 0 is a warm-up; a run-specific prefix defeats prompt caching
    $body = [ordered]@{
        model = $Model; stream = $true; max_tokens = $MaxTokens; temperature = 1.0; top_p = 0.95
        stream_options = @{ include_usage = $true }
        messages = @(@{ role = 'user'; content = ("Run {0}-{1}. " -f $r, [Guid]::NewGuid().ToString('N').Substring(0, 8)) + $prompt })
    }
    if ($Effort) { $body['reasoning_effort'] = $Effort }
    $req = New-Object System.Net.Http.HttpRequestMessage -ArgumentList ([System.Net.Http.HttpMethod]::Post), "$base/v1/chat/completions"
    $req.Content = New-Object System.Net.Http.StringContent -ArgumentList (ConvertTo-Json $body -Depth 6 -Compress), ([Text.Encoding]::UTF8), 'application/json'
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $resp = $http.SendAsync($req, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).Result
    if (-not $resp.IsSuccessStatusCode) { throw ('HTTP {0}: {1}' -f [int]$resp.StatusCode, $resp.Content.ReadAsStringAsync().Result) }
    $rd = New-Object IO.StreamReader -ArgumentList $resp.Content.ReadAsStreamAsync().Result
    $tFirst = $null; $tLast = $null; $pt = 0; $ct = 0; $chunks = 0
    while ($null -ne ($line = $rd.ReadLine())) {
        if (-not $line.StartsWith('data: ')) { continue }
        $data = $line.Substring(6)
        if ($data -eq '[DONE]') { break }
        $j = ConvertFrom-Json $data
        if ($j.usage) { $pt = [int]$j.usage.prompt_tokens; $ct = [int]$j.usage.completion_tokens }
        foreach ($ch in @($j.choices)) {
            if ($null -eq $ch -or $null -eq $ch.delta) { continue }
            $txt = [string]$ch.delta.content + [string]$ch.delta.reasoning_content
            if ($txt) { $now = $sw.Elapsed.TotalSeconds; if ($null -eq $tFirst) { $tFirst = $now }; $tLast = $now; $chunks++ }
        }
    }
    $rd.Dispose(); $resp.Dispose()
    if ($ct -le 0) { $ct = $chunks }
    $pp = if ($tFirst -gt 0) { $pt / $tFirst } else { 0 }
    $tg = if ($tLast -gt $tFirst) { ($ct - 1) / ($tLast - $tFirst) } else { 0 }
    $tag = if ($r -eq 0) { 'warm-up' } else { "run $r" }
    Write-Host ('{0,-8} prompt {1,5} tok in {2,6:N2}s = {3,7:N1} tok/s | generated {4,4} tok = {5,6:N1} tok/s' -f $tag, $pt, $tFirst, $pp, $ct, $tg)
    if ($r -gt 0) { $all += [pscustomobject]@{ PP = $pp; TG = $tg } }
}
$avgPP = ($all | Measure-Object PP -Average).Average
$avgTG = ($all | Measure-Object TG -Average).Average
Write-Host ('{0} (port {1}, model {2}): prompt {3:N0} tok/s, generation {4:N1} tok/s (average of {5} runs)' -f $Label, $Port, $Model, $avgPP, $avgTG, $Runs) -ForegroundColor Green
