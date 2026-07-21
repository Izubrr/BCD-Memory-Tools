#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Registers/unregisters the Scheduled Task that runs
    RestoreBadPagesOnBoot.ps1 at "At system startup" as SYSTEM.

.DESCRIPTION
    "At system startup" is the earliest autostart trigger Task Scheduler
    offers, and it runs before any user logs on. It is still userland,
    though - it fires well after the kernel has already read WHEA\BadPages
    for the current boot. See the header comment in
    RestoreBadPagesOnBoot.ps1 for why nothing earlier than a boot-start
    driver could act any sooner, and why this project deliberately does
    not go there.

.EXAMPLE
    .\Install-StartupTask.ps1 -Install
    .\Install-StartupTask.ps1 -Uninstall
    .\Install-StartupTask.ps1 -Status
#>

param(
    [switch]$Install,
    [switch]$Uninstall,
    [switch]$Status
)

$TaskName   = "BCDMemoryTools-RestoreBadPagesOnBoot"
$ScriptPath = Join-Path $PSScriptRoot "RestoreBadPagesOnBoot.ps1"

function Write-Status {
    param([string]$Message, [string]$Type = "Info")
    $color = switch ($Type) {
        "Success" { "Green" }
        "Warning" { "Yellow" }
        "Error"   { "Red" }
        default   { "Cyan" }
    }
    Write-Host $Message -ForegroundColor $color
}

function Install-Task {
    if (!(Test-Path $ScriptPath)) {
        Write-Status "ERROR: script not found at $ScriptPath" "Error"
        exit 1
    }

    $action = New-ScheduledTaskAction -Execute "powershell.exe" `
        -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$ScriptPath`""

    $trigger = New-ScheduledTaskTrigger -AtStartup

    $principal = New-ScheduledTaskPrincipal -UserId "SYSTEM" -LogonType ServiceAccount -RunLevel Highest

    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Minutes 5) -Priority 0

    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger `
        -Principal $principal -Settings $settings -Description `
        "Re-applies WHEA BadPages from config\BadPages_golden.bin if it was lost or altered. Part of BCDMemoryTools." `
        -Force | Out-Null

    Write-Status "Task '$TaskName' registered: runs as SYSTEM at system startup, before user logon." "Success"
}

function Uninstall-Task {
    $existing = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if (-not $existing) {
        Write-Status "Task '$TaskName' is not registered. Nothing to do." "Warning"
        return
    }
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    Write-Status "Task '$TaskName' removed." "Success"
}

function Show-Status {
    $existing = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if (-not $existing) {
        Write-Status "Task '$TaskName' is NOT registered." "Warning"
        return
    }
    $info = Get-ScheduledTaskInfo -TaskName $TaskName
    Write-Status "Task '$TaskName' is registered. State: $($existing.State)" "Success"
    Write-Status "Last run: $($info.LastRunTime)  Last result: $($info.LastTaskResult)  Next run: $($info.NextRunTime)" "Info"
}

if ($Install)   { Install-Task; return }
if ($Uninstall) { Uninstall-Task; return }
if ($Status)    { Show-Status; return }

Write-Status "Usage: .\Install-StartupTask.ps1 -Install | -Uninstall | -Status" "Warning"
