#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Manage the WHEA BadPages memory-exclusion list via the registry
    (Windows 10 2004+ / Windows 11), instead of bcdedit's {badmemory}.

.DESCRIPTION
    Reads/writes:
        HKLM\SYSTEM\CurrentControlSet\Control\WHEA
        Value: BadPages (REG_BINARY)

    Format confirmed empirically (not just from the sparse MS doc example):
    each record is 8 bytes, little-endian UInt64, holding the raw PFN.
    No flag bits were observed in real-world data - consecutive PFNs on a
    live system produced consecutive little-endian UInt64 values with no
    extra bits set.

    This completely avoids the bcdedit command-line length limit that
    breaks down for large PFN lists (thousands of pages) - registry writes
    go through the Win32 registry API, not a process command line, so
    there's no 32K-character ceiling to hit.

    IMPORTANT CAVEATS (please read):
    - This registry value is normally populated automatically by Predictive
      Failure Analysis (PFA) based on real ECC-reported errors. Manually
      seeding it with MemTest86-detected addresses is a community practice,
      not an officially documented/supported Microsoft workflow. It has
      matched real-world data in our verification, but there is no
      Microsoft guarantee of behavior.
    - Every write is preceded by an automatic backup of the previous value
      to a timestamped file so you can restore it if something looks wrong
      after a reboot.
    - A large, scattered bad-page list (thousands of pages) usually
      indicates a genuinely failing DIMM. Software exclusion is a
      workaround, not a fix - consider testing/replacing the module.

.EXAMPLE
    .\ManageBadPagesRegistry.ps1

.NOTES
    Option 1 (Add range) reads PFNs from config\memory_ranges.json next to this script.
    Expected format:
        { "pfns": "0x26D641 0x26D642 0x26D643 ..." }
    A single space-separated hex string, as copied from a MemTest86 error
    log - duplicates and gaps are fine. The script takes the min and max
    PFN found in that list, pads by 2 pages on each side as a safety
    margin (neighboring cells near a confirmed-bad address are more
    likely to be marginal too), and excludes the full contiguous range
    in between.

    Option 2 (Add exact list) reads the same config\memory_ranges.json
    file and blocks ONLY the exact PFNs listed - no min/max fill-in, no
    padding. Use this when you want to exclude precisely the addresses
    MemTest86 reported and nothing else.
#>

$RegPath        = "HKLM:\SYSTEM\CurrentControlSet\Control\WHEA"
$ValueName      = "BadPages"
$BackupDir      = "C:\BadPagesBackup"
$RangesJsonPath = Join-Path $PSScriptRoot "config\memory_ranges.json"
$GoldenPath     = Join-Path $PSScriptRoot "config\BadPages_golden.bin"
$InstallTaskScript = Join-Path $PSScriptRoot "Install-StartupTask.ps1"
$PadPages       = 2

function Write-Status {
    param([string]$Message, [string]$Type = "Info")
    $timestamp = Get-Date -Format "HH:mm:ss"
    $color = switch ($Type) {
        "Success" { "Green" }
        "Warning" { "Yellow" }
        "Error"   { "Red" }
        default   { "Cyan" }
    }
    Write-Host "[$timestamp] $Message" -ForegroundColor $color
}

function Test-AdminRights {
    $currentUser = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($currentUser)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-CurrentBadPages {
    # Returns a [UInt64[]] of currently-excluded PFNs, or an empty array.
    if (!(Test-Path $RegPath)) { return [UInt64[]]@() }

    $prop = Get-ItemProperty -Path $RegPath -Name $ValueName -ErrorAction SilentlyContinue
    if (-not $prop -or -not $prop.$ValueName) { return [UInt64[]]@() }

    [byte[]]$bytes = $prop.$ValueName
    if ($bytes.Length % 8 -ne 0) {
        throw "Existing BadPages value length ($($bytes.Length)) is not a multiple of 8 - refusing to touch an unexpected format."
    }

    $pfns = New-Object System.Collections.Generic.List[UInt64]
    $idx = 0
    while ($idx -le $bytes.Length - 8) {
        $pfns.Add([BitConverter]::ToUInt64($bytes, $idx))
        $idx += 8
    }
    return , $pfns.ToArray()
}

function ConvertTo-BadPagesBytes {
    param([UInt64[]]$Pfns)
    $bytes = New-Object System.Collections.Generic.List[byte]
    foreach ($pfn in $Pfns) {
        $bytes.AddRange([BitConverter]::GetBytes($pfn))
    }
    return , $bytes.ToArray()
}

function Backup-CurrentValue {
    if (!(Test-Path $BackupDir)) {
        New-Item -ItemType Directory -Path $BackupDir -Force | Out-Null
    }

    $timestamp = Get-Date -Format "yyyyMMdd_HHmmss"
    $backupPath = Join-Path $BackupDir "BadPages_backup_$timestamp.bin"

    $prop = Get-ItemProperty -Path $RegPath -Name $ValueName -ErrorAction SilentlyContinue
    if ($prop -and $prop.$ValueName) {
        [byte[]]$bytes = $prop.$ValueName
        [System.IO.File]::WriteAllBytes($backupPath, $bytes)
        Write-Status "Backed up current BadPages ($((Get-Item $backupPath).Length) bytes) to $backupPath" "Success"
    } else {
        # No existing value - record that explicitly so restore knows to delete, not write empty
        "NO_VALUE_PRESENT" | Set-Content -Path "$backupPath.novalue"
        Write-Status "No existing BadPages value - recorded that fact for restore purposes" "Success"
        $backupPath = "$backupPath.novalue"
    }

    return $backupPath
}

function Restore-FromBackup {
    param([string]$BackupPath)

    if ($BackupPath.EndsWith(".novalue")) {
        Remove-ItemProperty -Path $RegPath -Name $ValueName -ErrorAction SilentlyContinue
        Write-Status "Restored: removed BadPages value (none existed before)" "Success"
        return
    }

    [byte[]]$bytes = [System.IO.File]::ReadAllBytes($BackupPath)
    Set-ItemProperty -Path $RegPath -Name $ValueName -Value $bytes -Type Binary
    Write-Status "Restored BadPages from $BackupPath" "Success"
}

function Get-PfnListFromMemoryRangesJson {
    # Reads config\memory_ranges.json (format: { "pfns": "0x26D641 0x26D642 ..." })
    # and returns the parsed, de-duplicated [UInt64[]] list of PFNs - no range fill-in.
    if (!(Test-Path $RangesJsonPath)) {
        throw "memory_ranges.json not found at: $RangesJsonPath"
    }

    $json = Get-Content -Path $RangesJsonPath -Raw | ConvertFrom-Json
    if (-not $json.pfns -or [string]::IsNullOrWhiteSpace($json.pfns)) {
        throw "memory_ranges.json has no non-empty 'pfns' field."
    }

    $tokens = $json.pfns -split '\s+' | Where-Object { $_ -ne '' }
    if ($tokens.Count -eq 0) {
        throw "memory_ranges.json 'pfns' field contained no PFN values."
    }

    $pfns = New-Object System.Collections.Generic.List[UInt64]
    foreach ($tok in $tokens) {
        $hex = $tok.Trim()
        if ($hex.StartsWith('0x') -or $hex.StartsWith('0X')) { $hex = $hex.Substring(2) }
        $value = 0
        if (-not [UInt64]::TryParse($hex, [System.Globalization.NumberStyles]::HexNumber, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$value)) {
            throw "Invalid PFN token in memory_ranges.json: '$tok'"
        }
        $pfns.Add($value)
    }

    return , ($pfns | Sort-Object -Unique)
}

function Get-RangeFromMemoryRangesJson {
    # Finds the min/max PFN in memory_ranges.json and pads by $PadPages on each side.
    $pfns = Get-PfnListFromMemoryRangesJson

    # Measure-Object returns -Minimum/-Maximum as [Double]; cast back to UInt64
    # so large PFNs (which can exceed Double's 53-bit exact-integer range on a
    # system with enough RAM) and the later 'X' hex formatting are both safe.
    $minPfn = [UInt64](($pfns | Measure-Object -Minimum).Minimum)
    $maxPfn = [UInt64](($pfns | Measure-Object -Maximum).Maximum)

    $paddedMin = if ($minPfn -ge [UInt64]$PadPages) { $minPfn - [UInt64]$PadPages } else { [UInt64]0 }
    $paddedMax = $maxPfn + [UInt64]$PadPages

    Write-Status "Loaded $($pfns.Count) PFN entries from memory_ranges.json (unique tokens, duplicates/gaps allowed)" "Info"
    Write-Status "Raw min/max: 0x$($minPfn.ToString('X')) - 0x$($maxPfn.ToString('X'))" "Info"
    Write-Status "Padded by $PadPages page(s) each side: 0x$($paddedMin.ToString('X')) - 0x$($paddedMax.ToString('X'))" "Info"

    return $paddedMin, $paddedMax
}

function Add-BadPageRange {
    param([UInt64]$StartPFN, [UInt64]$EndPFN)

    $startPFN = $StartPFN
    $endPFN   = $EndPFN
    if ($endPFN -lt $startPFN) { throw "End PFN is before start PFN" }
    $totalNew = $endPFN - $startPFN + 1

    $MaxRangePages = 1MB / 4096 * 4096  # sanity ceiling: 4 GB worth of pages (~1,048,576 pages)
    if ($totalNew -gt $MaxRangePages) {
        throw "Range too large ($totalNew pages, $([Math]::Round($totalNew * 4096 / 1GB, 2)) GB) - refusing as a safety check. If this is really intended, edit `$MaxRangePages in the script."
    }

    Write-Status "Range: 0x$($startPFN.ToString('X')) - 0x$($endPFN.ToString('X')) ($totalNew pages, $([Math]::Round($totalNew * 4096 / 1MB, 2)) MB)" "Info"

    $existing = Get-CurrentBadPages
    Write-Status "Existing entries in BadPages: $($existing.Count)" "Info"

    $existingSet = New-Object System.Collections.Generic.HashSet[UInt64]
    foreach ($pfn in $existing) { [void]$existingSet.Add($pfn) }
    $newPfns = New-Object System.Collections.Generic.List[UInt64]
    for ($pfn = $startPFN; $pfn -le $endPFN; $pfn++) {
        if (-not $existingSet.Contains($pfn)) {
            $newPfns.Add($pfn)
        }
    }

    if ($newPfns.Count -eq 0) {
        Write-Status "All requested PFNs are already present. Nothing to do." "Success"
        return
    }

    Write-Status "New PFNs to add: $($newPfns.Count) (skipped $($totalNew - $newPfns.Count) already present)" "Info"

    Write-Host ""
    Write-Host "WARNING: This will modify a live kernel-read registry value!" -ForegroundColor Red
    Write-Host "A backup will be made first, but review the risks in the script header." -ForegroundColor Yellow
    Write-Host "Continue? [Y/N]: " -NoNewline -ForegroundColor Yellow
    $confirm = Read-Host
    if ($confirm -ne 'Y' -and $confirm -ne 'y') {
        Write-Status "Cancelled by user" "Warning"
        return
    }

    $backupPath = Backup-CurrentValue

    try {
        $merged = @($existing) + @($newPfns.ToArray())
        $mergedSorted = $merged | Sort-Object -Unique

        $bytes = ConvertTo-BadPagesBytes -Pfns $mergedSorted

        if (!(Test-Path $RegPath)) {
            New-Item -Path $RegPath -Force | Out-Null
        }
        Set-ItemProperty -Path $RegPath -Name $ValueName -Value $bytes -Type Binary

        # Verify by reading back
        $verify = Get-CurrentBadPages
        if ($verify.Count -eq $mergedSorted.Count) {
            Write-Status "SUCCESS: BadPages now contains $($verify.Count) entries" "Success"
        } else {
            throw "Verification mismatch: expected $($mergedSorted.Count) entries, found $($verify.Count) after write"
        }

        Write-Host ""
        Write-Status "REBOOT REQUIRED for the exclusion to take effect." "Warning"
        Write-Status "Backup saved: $backupPath" "Info"
        Write-Status "If anything looks wrong after reboot, run this script's Restore option with that backup file." "Info"

    } catch {
        Write-Status "ERROR: $($_.Exception.Message)" "Error"
        Write-Status "Restoring previous value from backup..." "Warning"
        Restore-FromBackup -BackupPath $backupPath
        throw
    }
}

function Add-BadPageExactList {
    param([UInt64[]]$Pfns)

    if ($Pfns.Count -eq 0) {
        Write-Status "No PFNs to add." "Warning"
        return
    }

    $sortedNew = $Pfns | Sort-Object -Unique
    Write-Status "Exact list: $($sortedNew.Count) unique PFN(s) - 0x$($sortedNew[0].ToString('X')) .. 0x$($sortedNew[-1].ToString('X')) (no range fill-in, no padding)" "Info"

    $existing = Get-CurrentBadPages
    Write-Status "Existing entries in BadPages: $($existing.Count)" "Info"

    $existingSet = New-Object System.Collections.Generic.HashSet[UInt64]
    foreach ($pfn in $existing) { [void]$existingSet.Add($pfn) }
    $newPfns = New-Object System.Collections.Generic.List[UInt64]
    foreach ($pfn in $sortedNew) {
        if (-not $existingSet.Contains($pfn)) {
            $newPfns.Add($pfn)
        }
    }

    if ($newPfns.Count -eq 0) {
        Write-Status "All requested PFNs are already present. Nothing to do." "Success"
        return
    }

    Write-Status "New PFNs to add: $($newPfns.Count) (skipped $($sortedNew.Count - $newPfns.Count) already present)" "Info"

    Write-Host ""
    Write-Host "WARNING: This will modify a live kernel-read registry value!" -ForegroundColor Red
    Write-Host "A backup will be made first, but review the risks in the script header." -ForegroundColor Yellow
    Write-Host "Continue? [Y/N]: " -NoNewline -ForegroundColor Yellow
    $confirm = Read-Host
    if ($confirm -ne 'Y' -and $confirm -ne 'y') {
        Write-Status "Cancelled by user" "Warning"
        return
    }

    $backupPath = Backup-CurrentValue

    try {
        $merged = @($existing) + @($newPfns.ToArray())
        $mergedSorted = $merged | Sort-Object -Unique

        $bytes = ConvertTo-BadPagesBytes -Pfns $mergedSorted

        if (!(Test-Path $RegPath)) {
            New-Item -Path $RegPath -Force | Out-Null
        }
        Set-ItemProperty -Path $RegPath -Name $ValueName -Value $bytes -Type Binary

        # Verify by reading back
        $verify = Get-CurrentBadPages
        if ($verify.Count -eq $mergedSorted.Count) {
            Write-Status "SUCCESS: BadPages now contains $($verify.Count) entries" "Success"
        } else {
            throw "Verification mismatch: expected $($mergedSorted.Count) entries, found $($verify.Count) after write"
        }

        Write-Host ""
        Write-Status "REBOOT REQUIRED for the exclusion to take effect." "Warning"
        Write-Status "Backup saved: $backupPath" "Info"
        Write-Status "If anything looks wrong after reboot, run this script's Restore option with that backup file." "Info"

    } catch {
        Write-Status "ERROR: $($_.Exception.Message)" "Error"
        Write-Status "Restoring previous value from backup..." "Warning"
        Restore-FromBackup -BackupPath $backupPath
        throw
    }
}

function Remove-AllBadPages {
    Write-Host "Remove ALL entries from BadPages? [Y/N]: " -NoNewline -ForegroundColor Yellow
    $confirm = Read-Host
    if ($confirm -ne 'Y' -and $confirm -ne 'y') {
        Write-Status "Cancelled" "Warning"
        return
    }

    $backupPath = Backup-CurrentValue
    Remove-ItemProperty -Path $RegPath -Name $ValueName -ErrorAction SilentlyContinue
    Write-Status "BadPages cleared. Backup saved: $backupPath" "Success"
    Write-Status "REBOOT REQUIRED to apply." "Warning"
}

function Restore-FromBackupMenu {
    if (!(Test-Path $BackupDir)) {
        Write-Status "No backup directory found ($BackupDir)" "Warning"
        return
    }
    $backups = Get-ChildItem -Path $BackupDir -File | Sort-Object LastWriteTime -Descending
    if ($backups.Count -eq 0) {
        Write-Status "No backups found in $BackupDir" "Warning"
        return
    }

    Write-Host ""
    Write-Host "Available backups (most recent first):"
    for ($i = 0; $i -lt $backups.Count; $i++) {
        Write-Host "  [$i] $($backups[$i].Name)  ($($backups[$i].LastWriteTime))"
    }
    Write-Host ""
    Write-Host "Enter number to restore (or blank to cancel): " -NoNewline -ForegroundColor Yellow
    $choice = Read-Host
    if ([string]::IsNullOrWhiteSpace($choice)) {
        Write-Status "Cancelled" "Warning"
        return
    }

    $index = 0
    if (-not [int]::TryParse($choice, [ref]$index) -or $index -lt 0 -or $index -ge $backups.Count) {
        Write-Status "Invalid selection: $choice" "Error"
        return
    }

    $selected = $backups[$index]
    Restore-FromBackup -BackupPath $selected.FullName
    Write-Status "REBOOT REQUIRED to apply the restored value." "Warning"
}

function Save-GoldenSnapshot {
    # Saves the CURRENT BadPages value as the trusted baseline that
    # RestoreBadPagesOnBoot.ps1 will restore to if the registry value is
    # ever lost or altered (BIOS/CMOS reset, registry cleaner, System
    # Restore, etc). Only this explicit action updates the golden file -
    # ordinary add/remove operations never touch it.
    $bytes = $null
    $prop = Get-ItemProperty -Path $RegPath -Name $ValueName -ErrorAction SilentlyContinue
    if ($prop -and $prop.$ValueName) {
        [byte[]]$bytes = $prop.$ValueName
    }

    if (-not $bytes -or $bytes.Length -eq 0) {
        Write-Status "BadPages is currently empty - nothing to save as golden. Add entries first (option 1 or 2)." "Warning"
        return
    }

    if (Test-Path $GoldenPath) {
        Write-Host ""
        Write-Host "A golden snapshot already exists ($GoldenPath)." -ForegroundColor Yellow
        Write-Host "Overwrite it with the CURRENT BadPages value ($($bytes.Length / 8) entries)? [Y/N]: " -NoNewline -ForegroundColor Yellow
        $confirm = Read-Host
        if ($confirm -ne 'Y' -and $confirm -ne 'y') {
            Write-Status "Cancelled" "Warning"
            return
        }
    }

    $configDir = Split-Path $GoldenPath -Parent
    if (!(Test-Path $configDir)) {
        New-Item -ItemType Directory -Path $configDir -Force | Out-Null
    }
    [System.IO.File]::WriteAllBytes($GoldenPath, $bytes)
    Write-Status "Saved golden snapshot: $($bytes.Length / 8) entries -> $GoldenPath" "Success"
    Write-Status "The startup task (if installed) will now enforce this exact list on every boot." "Info"
}

function Invoke-StartupTaskAction {
    param([string]$Action)

    if (!(Test-Path $InstallTaskScript)) {
        Write-Status "ERROR: $InstallTaskScript not found." "Error"
        return
    }
    switch ($Action) {
        "Install"   { & $InstallTaskScript -Install }
        "Uninstall" { & $InstallTaskScript -Uninstall }
        "Status"    { & $InstallTaskScript -Status }
    }
}

function Show-CurrentStatus {
    $pfns = Get-CurrentBadPages
    if ($pfns.Count -eq 0) {
        Write-Status "No bad pages currently recorded." "Info"
        return
    }
    Write-Status "Currently excluded pages: $($pfns.Count) ($([Math]::Round($pfns.Count * 4096 / 1MB, 2)) MB)" "Info"
    $sorted = $pfns | Sort-Object
    Write-Status "Lowest PFN:  0x$($sorted[0].ToString('X'))" "Info"
    Write-Status "Highest PFN: 0x$($sorted[-1].ToString('X'))" "Info"
}

function Main {
    Write-Host "===============================================" -ForegroundColor Green
    Write-Host "     WHEA BadPages Manager (registry-based)   " -ForegroundColor Green
    Write-Host "===============================================" -ForegroundColor Green
    Write-Host ""

    if (!(Test-AdminRights)) {
        Write-Status "Administrator privileges required!" "Error"
        exit 1
    }

    $build = [System.Environment]::OSVersion.Version.Build
    if ($build -lt 19042) {
        Write-Status "This OS build ($build) uses BCD {badmemory}, not the registry. This script targets build 19042+." "Error"
        exit 1
    }

    do {
        Write-Host ""
        Write-Host "Select action:" -ForegroundColor Yellow
        Write-Host "1. Add PFN range from config\memory_ranges.json to BadPages (min/max +/- $PadPages page padding)"
        Write-Host "2. Add EXACT PFN list from config\memory_ranges.json to BadPages (no range fill-in, no padding)"
        Write-Host "3. Remove ALL entries from BadPages"
        Write-Host "4. Show current status"
        Write-Host "5. Restore from a previous backup"
        Write-Host "6. Save CURRENT BadPages as the golden snapshot (used by boot-time auto-restore)"
        Write-Host "7. Install boot-time auto-restore (Scheduled Task, runs as SYSTEM at startup)"
        Write-Host "8. Uninstall boot-time auto-restore"
        Write-Host "9. Show boot-time auto-restore status"
        Write-Host "0. Exit"
        Write-Host ""
        Write-Host "Choice (0-9): " -NoNewline -ForegroundColor Yellow
        $choice = Read-Host

        switch ($choice) {
            "1" {
                try {
                    $rangeStart, $rangeEnd = Get-RangeFromMemoryRangesJson
                    Add-BadPageRange -StartPFN $rangeStart -EndPFN $rangeEnd
                } catch {
                    Write-Status "ERROR: $($_.Exception.Message)" "Error"
                }
            }
            "2" {
                try {
                    $pfnList = Get-PfnListFromMemoryRangesJson
                    Add-BadPageExactList -Pfns $pfnList
                } catch {
                    Write-Status "ERROR: $($_.Exception.Message)" "Error"
                }
            }
            "3" { Remove-AllBadPages }
            "4" { Show-CurrentStatus }
            "5" { Restore-FromBackupMenu }
            "6" { Save-GoldenSnapshot }
            "7" { Invoke-StartupTaskAction -Action "Install" }
            "8" { Invoke-StartupTaskAction -Action "Uninstall" }
            "9" { Invoke-StartupTaskAction -Action "Status" }
            "0" { Write-Status "Exiting..." "Info" }
            default { Write-Status "Invalid choice" "Warning" }
        }

        if ($choice -ne "0") {
            Write-Host ""
            Write-Host "Press any key to continue..." -ForegroundColor Gray
            $null = $Host.UI.RawUI.ReadKey("NoEcho,IncludeKeyDown")
        }
    } while ($choice -ne "0")
}

Main