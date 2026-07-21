#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Boot-time guard: re-applies the WHEA BadPages registry value from a
    trusted "golden" snapshot if it has been lost or altered since the
    snapshot was taken.

.DESCRIPTION
    Intended to run as early as Windows' supported autostart mechanisms
    allow: a Scheduled Task triggered "At system startup", running as
    SYSTEM before user logon. See Install-StartupTask.ps1 to register it.

    IMPORTANT LIMITATION (by design, not a bug):
    The kernel reads HKLM\SYSTEM\CurrentControlSet\Control\WHEA\BadPages
    exactly once, during memory-manager init, far earlier than Task
    Scheduler (or any other userland mechanism) can run. So this script
    can NEVER un-exclude/re-exclude pages for the CURRENT boot - by the
    time it runs, the current session's memory map is already fixed.
    What it DOES do: make sure the value is correct in the registry
    again, so that the NEXT reboot picks it up. It never reboots the
    machine automatically - it writes a warning to the log and to the
    console/event log so a human decides when to reboot.

    Comparison is a byte-for-byte match against config\BadPages_golden.bin.
    That golden file is only ever created/updated by an explicit menu
    action in BlockBadMemory.ps1 - never by this script - so an ordinary
    automatic backup taken before a bad write can't accidentally become
    the "trusted" source of truth.
#>

$RegPath      = "HKLM:\SYSTEM\CurrentControlSet\Control\WHEA"
$ValueName    = "BadPages"
$GoldenPath   = Join-Path $PSScriptRoot "config\BadPages_golden.bin"
$BackupDir    = "C:\BadPagesBackup"
$LogDir       = Join-Path $PSScriptRoot "logs"
$LogPath      = Join-Path $LogDir "RestoreBadPagesOnBoot.log"

function Write-Log {
    param([string]$Message, [string]$Type = "Info")
    if (!(Test-Path $LogDir)) {
        New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
    }
    $line = "[{0}] [{1}] {2}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Type, $Message
    Add-Content -Path $LogPath -Value $line
    try { Write-Host $line } catch {}
}

function Get-CurrentBadPagesBytes {
    $prop = Get-ItemProperty -Path $RegPath -Name $ValueName -ErrorAction SilentlyContinue
    if (-not $prop -or -not $prop.$ValueName) { return $null }
    return [byte[]]$prop.$ValueName
}

function Backup-CurrentValue {
    if (!(Test-Path $BackupDir)) {
        New-Item -ItemType Directory -Path $BackupDir -Force | Out-Null
    }
    $timestamp = Get-Date -Format "yyyyMMdd_HHmmss"
    $backupPath = Join-Path $BackupDir "BadPages_preboot-restore_$timestamp.bin"

    $bytes = Get-CurrentBadPagesBytes
    if ($null -ne $bytes) {
        [System.IO.File]::WriteAllBytes($backupPath, $bytes)
        Write-Log "Backed up pre-restore BadPages ($($bytes.Length) bytes) to $backupPath"
    } else {
        "NO_VALUE_PRESENT" | Set-Content -Path "$backupPath.novalue"
        Write-Log "No existing BadPages value before restore - recorded that fact"
    }
}

function Test-BytesEqual {
    param([byte[]]$A, [byte[]]$B)
    if ($null -eq $A -or $null -eq $B) { return $false }
    if ($A.Length -ne $B.Length) { return $false }
    for ($i = 0; $i -lt $A.Length; $i++) {
        if ($A[$i] -ne $B[$i]) { return $false }
    }
    return $true
}

function Main {
    Write-Log "=== Boot-time BadPages check starting ==="

    $build = [System.Environment]::OSVersion.Version.Build
    if ($build -lt 19042) {
        Write-Log "OS build ($build) predates the registry-based BadPages (uses BCD {badmemory} instead). Nothing to do." "Warning"
        return
    }

    if (!(Test-Path $GoldenPath)) {
        Write-Log "No golden snapshot at $GoldenPath - nothing to enforce. Use BlockBadMemory.ps1 to save one." "Warning"
        return
    }

    [byte[]]$golden = [System.IO.File]::ReadAllBytes($GoldenPath)
    if ($golden.Length -eq 0 -or ($golden.Length % 8) -ne 0) {
        Write-Log "Golden snapshot at $GoldenPath is empty or not a multiple of 8 bytes - refusing to use it." "Error"
        return
    }

    $current = Get-CurrentBadPagesBytes

    if (Test-BytesEqual -A $current -B $golden) {
        Write-Log "BadPages matches golden snapshot ($($golden.Length / 8) entries). Nothing to do." "Success"
        return
    }

    $currentCount = if ($current) { $current.Length / 8 } else { 0 }
    Write-Log "BadPages MISMATCH: registry has $currentCount entries, golden has $($golden.Length / 8). Restoring golden snapshot." "Warning"

    Backup-CurrentValue

    try {
        if (!(Test-Path $RegPath)) {
            New-Item -Path $RegPath -Force | Out-Null
        }
        Set-ItemProperty -Path $RegPath -Name $ValueName -Value $golden -Type Binary

        $verify = Get-CurrentBadPagesBytes
        if (Test-BytesEqual -A $verify -B $golden) {
            Write-Log "SUCCESS: BadPages restored from golden snapshot ($($golden.Length / 8) entries)." "Success"
        } else {
            Write-Log "ERROR: verification failed after write - registry does not match golden snapshot." "Error"
            return
        }
    } catch {
        Write-Log "ERROR restoring BadPages: $($_.Exception.Message)" "Error"
        return
    }

    Write-Log "NOTE: this restore applies to the NEXT reboot, not the current session - the kernel already read BadPages earlier this boot. No automatic reboot was performed." "Warning"

    try {
        $eventSource = "BCDMemoryTools"
        if (-not [System.Diagnostics.EventLog]::SourceExists($eventSource)) {
            New-EventLog -LogName Application -Source $eventSource -ErrorAction SilentlyContinue
        }
        Write-EventLog -LogName Application -Source $eventSource -EventId 1001 -EntryType Warning `
            -Message "WHEA BadPages was missing/altered and has been restored from the golden snapshot. A reboot is required for the memory exclusion to take effect again." `
            -ErrorAction SilentlyContinue
    } catch {
        # Event log write is best-effort only; the file log above is authoritative.
    }
}

Main
