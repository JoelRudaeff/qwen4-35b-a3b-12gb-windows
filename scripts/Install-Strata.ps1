<#
.SYNOPSIS
    Install the Strata Terminal to D:\Strata from the release files in D:\Strata-dl, but only after
    checking install.ps1's SHA-256:
      1. against the digest pinned below (checked by hand on 2026-12-18), and
      2. against the release's SHA256SUMS.txt.
    The pin is what proves authenticity: SHA256SUMS.txt comes from the same release as the
    installer, so on its own it only proves the download is intact. For a newer Strata release,
    check its digest on the release page and pass it with -ExpectedSha256.
    -VerifyOnly checks the hashes and stops without installing.
#>
param(
    [string]$DownloadDir = 'D:\Strata-dl',
    [string]$DataDir = 'D:\Strata',
    [string]$ExpectedSha256 = '',
    [switch]$VerifyOnly
)
$ErrorActionPreference = 'Stop'

# install.ps1 of the Strata release installed on 2026-12-18 (see AUDIT.md, L1)
$Pinned = '231b6323ecd99b42ac645056a9c5d162b2e1610ad6d4a8956b24de996c86dde9'

$installer = Join-Path $DownloadDir 'install.ps1'
$sums = Join-Path $DownloadDir 'SHA256SUMS.txt'
if (-not (Test-Path $installer)) { Write-Host ('Not found: {0}. Download the Strata release there first.' -f $installer) -ForegroundColor Red; exit 1 }

$actual = (Get-FileHash -Path $installer -Algorithm SHA256).Hash.ToLowerInvariant()
Write-Host ('install.ps1 SHA-256: {0}' -f $actual)

$expected = $(if ($ExpectedSha256) { $ExpectedSha256.Trim().ToLowerInvariant() } else { $Pinned })
if ($expected -notmatch '^[0-9a-f]{64}$') {
    Write-Host 'No valid expected SHA-256 (the pin is not set). Pass -ExpectedSha256 with the digest from the release page.' -ForegroundColor Red
    exit 1
}
if ($actual -ne $expected) {
    Write-Host ('SHA-256 mismatch: expected {0}. Not running the installer.' -f $expected) -ForegroundColor Red
    exit 1
}

if (Test-Path $sums) {
    $line = Get-Content -Path $sums | Where-Object { $_ -match '^\s*([0-9a-fA-F]{64})\s+\*?(.+?)\s*$' -and $Matches[2] -match '(^|[\\/])install\.ps1$' } | Select-Object -First 1
    if (-not $line) { Write-Host 'SHA256SUMS.txt has no line for install.ps1. Not running the installer.' -ForegroundColor Red; exit 1 }
    $listed = ([regex]::Match($line, '[0-9a-fA-F]{64}')).Value.ToLowerInvariant()
    if ($listed -ne $actual) { Write-Host 'install.ps1 does not match SHA256SUMS.txt. Not running the installer.' -ForegroundColor Red; exit 1 }
    Write-Host 'Matches the pinned digest and SHA256SUMS.txt.' -ForegroundColor Green
}
else { Write-Host 'Matches the pinned digest (no SHA256SUMS.txt next to it).' -ForegroundColor Green }

if ($VerifyOnly) { exit 0 }
$env:STRATA_DATA_DIR = $DataDir
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $installer
exit $LASTEXITCODE
