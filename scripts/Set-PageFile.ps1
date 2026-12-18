<#
.SYNOPSIS
    Give Windows a fixed 32 GB page file on D: (NVMe SSD) so Strata can keep ~14 GB of Qwen4's
    experts in locked RAM without running out of commit memory (81 tok/s instead of ~59).
    C: keeps its own system-managed page file.
      Set-PageFile.ps1          apply (asks for administrator rights), check D:, and try to
                                switch the D: page file on right away (no reboot needed if it works)
      Set-PageFile.ps1 -Undo    back to Windows' default (system-managed page file on C: only)
      -NoPause                  do not wait for Enter at the end
    Everything shown is also written to Set-PageFile.log next to this script.
#>
param([switch]$Undo, [int]$SizeMiB = 32768, [switch]$NoPause)
$ErrorActionPreference = 'Stop'

$admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $admin) {
    # re-run this script elevated (Windows shows its UAC prompt)
    $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"{0}"' -f $PSCommandPath), '-SizeMiB', [string]$SizeMiB)
    if ($Undo) { $a += '-Undo' }
    if ($NoPause) { $a += '-NoPause' }
    try { $p = Start-Process -FilePath 'powershell.exe' -ArgumentList $a -Verb RunAs -Wait -PassThru; exit $p.ExitCode }
    catch { Write-Host 'Administrator permission was not given; nothing was changed.' -ForegroundColor Yellow; exit 1 }
}

$logDir = if ((Split-Path -Leaf $PSScriptRoot) -ieq 'scripts') { Split-Path -Parent $PSScriptRoot } else { $PSScriptRoot }
$logFile = Join-Path $logDir 'Set-PageFile.log'
try { Start-Transcript -Path $logFile -Force | Out-Null } catch { }

function Show-State {
    $cs = Get-CimInstance Win32_ComputerSystem
    Write-Host ('  Automatic (system-managed on all drives): {0}' -f $cs.AutomaticManagedPagefile)
    foreach ($s in @(Get-CimInstance Win32_PageFileSetting)) {
        $size = if ($s.MaximumSize -eq 0) { 'system-managed size' } else { '{0}-{1} MB' -f $s.InitialSize, $s.MaximumSize }
        Write-Host ('  setting {0}: {1}' -f $s.Name, $size)
    }
    foreach ($u in @(Get-CimInstance Win32_PageFileUsage)) {
        Write-Host ('  ACTIVE  {0}: {1} MB allocated' -f $u.Name, $u.AllocatedBaseSize)
    }
    $os = Get-CimInstance Win32_OperatingSystem
    Write-Host ('  Commit limit: {0:N1} GiB' -f ($os.TotalVirtualMemorySize / 1MB))
}

function Set-PageFileSetting([string]$Name, [uint32]$Initial, [uint32]$Maximum) {
    $pf = Get-WmiObject -Class Win32_PageFileSetting | Where-Object { $_.Name -ieq $Name }
    if (-not $pf) { $pf = Set-WmiInstance -Class Win32_PageFileSetting -Arguments @{ Name = $Name } }
    $pf.InitialSize = $Initial
    $pf.MaximumSize = $Maximum
    [void]$pf.Put()
}

function Invoke-Check([string]$Title, [scriptblock]$Block) {
    Write-Host ('--- ' + $Title)
    try { & $Block 2>&1 | Out-String -Width 160 | Write-Host } catch { Write-Host ('  (failed: ' + $_.Exception.Message + ')') }
}

function Show-Diagnosis {
    Write-Host ''
    Write-Host '=== Why was D:\pagefile.sys not created at boot? (admin checks) ===' -ForegroundColor Cyan
    Invoke-Check 'BitLocker status of D:' { manage-bde -status D: }
    Invoke-Check 'NTFS dirty bit on D:' { fsutil dirty query D: }
    Invoke-Check 'NTFS info of D:' { fsutil fsinfo ntfsinfo D: }
    Invoke-Check 'File system filter drivers attached to D:' { fltmc instances -v D: }
    Invoke-Check 'Existing page file on D: (hidden/system files)' { Get-ChildItem -Path 'D:\' -Force -Filter 'pagefile.sys' -ErrorAction SilentlyContinue | Format-Table Name, Length, LastWriteTime -AutoSize }
    Invoke-Check 'Page-file related events in the System log (last 2 days)' {
        Get-WinEvent -FilterHashtable @{ LogName = 'System'; StartTime = (Get-Date).AddDays(-2) } -ErrorAction SilentlyContinue |
            Where-Object { $_.Message -match 'paging file|pagefile|page file|virtual memory' } |
            Select-Object -First 20 | Format-List TimeCreated, Id, ProviderName, Message
    }
    Invoke-Check 'Boot-time disk/volume events for D: (volmgr, Ntfs, disk, stornvme; last 2 days)' {
        Get-WinEvent -FilterHashtable @{ LogName = 'System'; StartTime = (Get-Date).AddDays(-2); Level = 1, 2, 3 } -ErrorAction SilentlyContinue |
            Where-Object { $_.ProviderName -match 'volmgr|Ntfs|disk|stornvme|partmgr|volsnap|BitLocker|FVE' } |
            Select-Object -First 20 | Format-List TimeCreated, Id, ProviderName, Message
    }
}

# Create the page file now through the same kernel call Windows uses at boot.
# The NTSTATUS it returns says exactly why Windows refuses D:, if it does.
$pinvoke = @'
using System;
using System.Runtime.InteropServices;
public static class PageFileNative {
    [StructLayout(LayoutKind.Sequential)]
    public struct UNICODE_STRING { public ushort Length; public ushort MaximumLength; public IntPtr Buffer; }
    [DllImport("ntdll.dll")] public static extern int RtlAdjustPrivilege(int Privilege, bool Enable, bool CurrentThread, out bool Enabled);
    [DllImport("ntdll.dll")] public static extern int NtCreatePagingFile(ref UNICODE_STRING Name, ref long MinimumSize, ref long MaximumSize, uint Priority);
    public static int Create(string ntPath, long minBytes, long maxBytes) {
        bool was;
        int st = RtlAdjustPrivilege(15, true, false, out was);   // SeCreatePagefilePrivilege
        if (st != 0) return st;
        UNICODE_STRING us = new UNICODE_STRING();
        us.Buffer = Marshal.StringToHGlobalUni(ntPath);
        us.Length = (ushort)(ntPath.Length * 2);
        us.MaximumLength = (ushort)(us.Length + 2);
        try { return NtCreatePagingFile(ref us, ref minBytes, ref maxBytes, 0); }
        finally { Marshal.FreeHGlobal(us.Buffer); }
    }
}
'@

function Enable-PageFileNow([int]$MiB) {
    Write-Host ''
    Write-Host '=== Switching D:\pagefile.sys on now (no reboot) ===' -ForegroundColor Cyan
    if (@(Get-CimInstance Win32_PageFileUsage | Where-Object { $_.Name -ieq 'D:\pagefile.sys' }).Count -gt 0) {
        Write-Host '  D:\pagefile.sys is already active.'
        return
    }
    Add-Type -TypeDefinition $pinvoke
    $bytes = [long]$MiB * 1MB
    $st = [PageFileNative]::Create('\??\D:\pagefile.sys', $bytes, $bytes)
    $hex = '0x{0:X8}' -f $st
    $known = @{
        '0x00000000' = 'success'
        '0xC0000061' = 'STATUS_PRIVILEGE_NOT_HELD'
        '0xC000007F' = 'STATUS_DISK_FULL'
        '0xC0000022' = 'STATUS_ACCESS_DENIED'
        '0xC0000043' = 'STATUS_SHARING_VIOLATION (file in use)'
        '0xC000000D' = 'STATUS_INVALID_PARAMETER'
        '0xC0000010' = 'STATUS_INVALID_DEVICE_REQUEST (volume type not allowed for paging)'
        '0xC00000BB' = 'STATUS_NOT_SUPPORTED'
        '0xC0000034' = 'STATUS_OBJECT_NAME_NOT_FOUND'
        '0xC000003A' = 'STATUS_OBJECT_PATH_NOT_FOUND'
        '0xC0000017' = 'STATUS_NO_MEMORY'
        '0xC00002B6' = 'STATUS_DEVICE_REMOVED'
    }
    $name = if ($known.ContainsKey($hex)) { $known[$hex] } else { 'see ntstatus.h' }
    Write-Host ('  NtCreatePagingFile result: {0} ({1})' -f $hex, $name)
    if ($st -eq 0) { Write-Host '  D:\pagefile.sys is active now; no reboot needed for it.' -ForegroundColor Green }
    else { Write-Host '  Windows refused to create it; the code above is the reason.' -ForegroundColor Yellow }
}

$code = 0
try {
    Write-Host ('Set-PageFile.ps1, {0}, admin={1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $admin)
    Write-Host 'Before:'
    Show-State
    $cs = Get-WmiObject -Class Win32_ComputerSystem -EnableAllPrivileges
    if ($Undo) {
        foreach ($pf in @(Get-WmiObject -Class Win32_PageFileSetting | Where-Object { $_.Name -ieq 'D:\pagefile.sys' })) { [void]$pf.Delete() }
        $cs.AutomaticManagedPagefile = $true
        [void]$cs.Put()
    }
    else {
        $free = [int]((Get-PSDrive -Name D).Free / 1MB)
        if ($free -lt $SizeMiB + 10240) { throw ('D: has only {0} MB free; need {1} MB plus 10 GB to spare.' -f $free, $SizeMiB) }
        $cs.AutomaticManagedPagefile = $false
        [void]$cs.Put()
        Set-PageFileSetting 'C:\pagefile.sys' 0 0               # C: stays system-managed
        Set-PageFileSetting 'D:\pagefile.sys' $SizeMiB $SizeMiB   # fixed size on the NVMe D:
        Show-Diagnosis
        try { Enable-PageFileNow $SizeMiB } catch { Write-Host ('  Live switch-on failed: ' + $_.Exception.Message) -ForegroundColor Yellow }
    }
    Write-Host ''
    Write-Host 'After:'
    Show-State
    Write-Host 'Done. The registry setting applies at every restart.' -ForegroundColor Green
}
catch { Write-Host ('ERROR: ' + $_.Exception.Message) -ForegroundColor Red; $code = 1 }
try { Stop-Transcript | Out-Null } catch { }
Write-Host ''
if (-not $NoPause) { Read-Host 'Press Enter to close' }
exit $code
