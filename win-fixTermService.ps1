<#
.SYNOPSIS
  Detects or repairs a disabled TermService startup value in an OFFLINE Windows SYSTEM hive.
.DESCRIPTION
  Lab prototype for an Azure VM Repair helper VM. Does not change the live repair host.
  DetectOnly is read-only with respect to registry values; reg.exe load may still update
  hive metadata. A true forensic read-only mode requires a separate hive-copy workflow.
  A repair requires explicit RestoreStart (2 or 3); no guessed default is applied.
.PARAMETER WindowsDrive
  Attached Windows OS volume, e.g. F:. If omitted, exactly one eligible volume must be found.
.PARAMETER DetectOnly
  String 'true' (default) or 'false', compatible with CLI string parameter transport.
.PARAMETER RestoreStart
  Explicit known-good original TermService Start value: 2 or 3. Required for repair.
.EXAMPLE
  .\win-fix-termservice.ps1 -WindowsDrive F: -DetectOnly true
.EXAMPLE
  .\win-fix-termservice.ps1 -WindowsDrive F: -DetectOnly false -RestoreStart 3
.NOTES
  Lab only. Test on disposable VM with OS disk snapshot. Requires elevated Windows PowerShell.
  Status 0: successful detection/no-op/repair; 1: failure or incomplete cleanup.
#>
[CmdletBinding()]
param(
    [ValidatePattern('^[A-Za-z]:$')]
    [string]$WindowsDrive,
    [ValidateSet('true','false')]
    [string]$DetectOnly = 'true',
    [ValidateSet('2','3')]
    [string]$RestoreStart
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$runId = (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0,8)
$logDir = Join-Path $env:ProgramData 'VmRepairLab\TermService'
$logPath = Join-Path $logDir "win-fix-termservice-$runId.log"
$hiveMount = 'VMREPAIR_TERMSERVICE_' + $runId.Replace('-','_')
$mountNative = "HKLM\$hiveMount"
$mountPs = "Registry::HKEY_LOCAL_MACHINE\$hiveMount"
$loaded = $false
$changed = $false
$originalStart = $null
$serviceKey = $null
$exitCode = 1
$cleanupOk = $true
$backupPath = $null
$startTime = Get-Date

function Write-Log {
    param([ValidateSet('INFO','WARN','ERROR','RESULT')][string]$Level,[string]$Message)
    $line = '[{0}] [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-ddTHH:mm:ssK'),$Level,$Message
    Write-Output $line
    if (Test-Path -LiteralPath $logDir) {
        try { Add-Content -LiteralPath $logPath -Value $line -Encoding UTF8 -ErrorAction Stop }
        catch { Write-Warning "Unable to append local log: $($_.Exception.Message)" }
    }
}
function Invoke-Reg {
    param([string[]]$Arguments,[string]$Label)
    $result = & reg.exe @Arguments 2>&1
    $code = $LASTEXITCODE
    if ($code -ne 0) { throw "$Label failed (reg.exe exit $code): $($result -join ' ')" }
}
function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $p = New-Object Security.Principal.WindowsPrincipal($id)
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}
function Test-WindowsDisk {
    param([string]$Drive)
    return (Test-Path -LiteralPath (Join-Path $Drive 'Windows\System32\Config\SYSTEM')) -and
           (Test-Path -LiteralPath (Join-Path $Drive 'Windows\System32\ntoskrnl.exe'))
}
function Get-DiskNumberForDrive {
    param([string]$Drive)
    $letter = $Drive.Substring(0,1)
    $partition = Get-Partition -DriveLetter $letter -ErrorAction Stop
    return [int]$partition.DiskNumber
}

try {
    if (-not (Test-Admin)) { throw 'Administrator privileges are required.' }
    if ($DetectOnly -eq 'false' -and [string]::IsNullOrWhiteSpace($RestoreStart)) {
        throw 'Repair mode requires -RestoreStart 2 or -RestoreStart 3. No default is assumed.'
    }
    New-Item -Path $logDir -ItemType Directory -Force -ErrorAction Stop | Out-Null
    Write-Log INFO "Start. Mode=$DetectOnly (true means detection only). RunId=$runId"
    $hostDrive = $env:SystemDrive.TrimEnd('\').ToUpperInvariant()
    $hostDisk = Get-DiskNumberForDrive -Drive $hostDrive
    if ([string]::IsNullOrWhiteSpace($WindowsDrive)) {
        $candidates = @()
        foreach ($v in @(Get-Volume -ErrorAction Stop)) {
            if (-not $v.DriveLetter) { continue }
            $d = ([string]$v.DriveLetter + ':').ToUpperInvariant()
            if ($d -eq $hostDrive) { continue }
            try {
                if ((Get-DiskNumberForDrive -Drive $d) -ne $hostDisk -and (Test-WindowsDisk -Drive $d)) {
                    $candidates += $d
                }
            } catch { Write-Log WARN "Skipping candidate $d: $($_.Exception.Message)" }
        }
        if ($candidates.Count -ne 1) {
            throw "Expected exactly one attached Windows volume, found $($candidates.Count): $($candidates -join ', '). Supply -WindowsDrive explicitly."
        }
        $WindowsDrive = $candidates[0]
    }
    $WindowsDrive = $WindowsDrive.ToUpperInvariant()
    if ($WindowsDrive -eq $hostDrive) { throw 'Refusing to use the repair host OS volume.' }
    if ((Get-DiskNumberForDrive -Drive $WindowsDrive) -eq $hostDisk) {
        throw 'Refusing to use a partition on the repair host OS disk.'
    }
    if (-not (Test-WindowsDisk -Drive $WindowsDrive)) {
        throw "Not a validated offline Windows volume: $WindowsDrive"
    }
    $hiveFile = Join-Path $WindowsDrive 'Windows\System32\Config\SYSTEM'
    Write-Log INFO "Validated offline target $WindowsDrive; host disk $hostDisk excluded."
    if (Test-Path -LiteralPath $mountPs) { throw "Registry mount collision: $mountNative" }

    # In repair mode, backup is on the REPAIR HOST, not on the affected disk.
    if ($DetectOnly -eq 'false') {
        $backupPath = Join-Path $logDir "SYSTEM-before-$runId.bak"
        Copy-Item -LiteralPath $hiveFile -Destination $backupPath -ErrorAction Stop
        if ((Get-FileHash -LiteralPath $hiveFile -Algorithm SHA256).Hash -ne
            (Get-FileHash -LiteralPath $backupPath -Algorithm SHA256).Hash) {
            throw 'SYSTEM hive backup hash mismatch; refusing repair.'
        }
        Write-Log INFO "Verified offline SYSTEM hive backup on repair host: $backupPath"
    }
    Invoke-Reg -Arguments @('load',$mountNative,$hiveFile) -Label 'Load offline SYSTEM hive'
    $loaded = $true
    $select = Join-Path $mountPs 'Select'
    $current = [int](Get-ItemPropertyValue -LiteralPath $select -Name Current -ErrorAction Stop)
    if ($current -lt 1 -or $current -gt 999) { throw "Invalid SYSTEM Select Current: $current" }
    $controlSet = 'ControlSet{0:D3}' -f $current
    $serviceKey = Join-Path $mountPs "$controlSet\Services\TermService"
    if (-not (Test-Path -LiteralPath $serviceKey)) { throw "Missing TermService key in $controlSet" }
    $originalStart = [int](Get-ItemPropertyValue -LiteralPath $serviceKey -Name Start -ErrorAction Stop)
    Write-Log RESULT "Offline TermService Start=$originalStart ($controlSet)"
    if ($originalStart -ne 4) {
        Write-Log RESULT 'No supported repair required. This script only handles Start=4.'
    } elseif ($DetectOnly -eq 'true') {
        Write-Log RESULT 'Detected disabled TermService (Start=4). No registry value changed.'
    } else {
        $desired = [int]$RestoreStart
        Write-Log INFO "Applying targeted repair: Start=4 to Start=$desired"
        # Mark changed before write: a write may succeed and then throw.
        $changed = $true
        Set-ItemProperty -LiteralPath $serviceKey -Name Start -Type DWord -Value $desired -ErrorAction Stop
        $actual = [int](Get-ItemPropertyValue -LiteralPath $serviceKey -Name Start -ErrorAction Stop)
        if ($actual -ne $desired) { throw "Verification failed: expected $desired, read $actual" }
        Write-Log RESULT "Offline TermService Start verified: $actual"
    }
    $exitCode = 0
} catch {
    Write-Log ERROR $_.Exception.Message
    $exitCode = 1
} finally {
    if ($changed -and $exitCode -ne 0 -and $loaded -and $serviceKey -and $null -ne $originalStart) {
        try {
            Set-ItemProperty -LiteralPath $serviceKey -Name Start -Type DWord -Value ([int]$originalStart) -ErrorAction Stop
            $check = [int](Get-ItemPropertyValue -LiteralPath $serviceKey -Name Start -ErrorAction Stop)
            if ($check -ne [int]$originalStart) { throw 'Rollback verification mismatch.' }
            Write-Log WARN "Targeted rollback succeeded: Start=$check"
        } catch { Write-Log ERROR "Targeted rollback failed: $($_.Exception.Message)" }
    }
    if ($loaded) {
        # Release PowerShell registry provider handles before unloading.
        $serviceKey = $null
        [GC]::Collect()
        [GC]::WaitForPendingFinalizers()
        $unloaded = $false
        for ($attempt = 1; $attempt -le 3; $attempt++) {
            $unloadOutput = & reg.exe unload $mountNative 2>&1
            if ($LASTEXITCODE -eq 0) { $unloaded = $true; break }
            Write-Log WARN "Unload attempt $attempt failed: $($unloadOutput -join ' ')"
            Start-Sleep -Seconds 2
            [GC]::Collect()
            [GC]::WaitForPendingFinalizers()
        }
        if (-not $unloaded) {
            Write-Log ERROR "Could not unload $mountNative. Do not restore the disk until resolved."
            $cleanupOk = $false
            $exitCode = 1
        } else { Write-Log INFO 'Offline hive unloaded successfully.' }
    }
    $seconds = [math]::Round(((Get-Date)-$startTime).TotalSeconds,2)
    Write-Log RESULT "Status=$exitCode; CleanupOK=$cleanupOk; DurationSeconds=$seconds; Log=$logPath"
    if ($backupPath) { Write-Log INFO "Backup=$backupPath (on repair host; preserve before deleting repair VM)" }
}
exit $exitCode
