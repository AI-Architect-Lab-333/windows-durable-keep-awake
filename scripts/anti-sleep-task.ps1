#Requires -Version 5.1
# anti-sleep-task (Windows) — DURABLE keep-awake that survives a Windows logoff.
#
# The sibling script anti-sleep.ps1 spawns a hidden DETACHED process. That survives
# the agent's shell, but NOT a user logoff (the whole session is reaped). This script
# registers a Scheduled Task that runs the SAME worker as SYSTEM (session 0), so the
# keep-awake keeps holding across a logoff — the Windows equivalent of a macOS LaunchAgent.
#
# Subcommands: install SECONDS [flags] [-AtStartup] [-Start] | start | state | remove
# flags: 'ds' = display+system (default), 's' = system only.
# NOTE: from SYSTEM/session 0 the DISPLAY assertion cannot hold a physical monitor awake;
#       what matters for unattended compute is the SYSTEM assertion, which DOES hold.
#
# install / start / remove require an ELEVATED shell (SYSTEM task registration needs admin).
# 'state' is read-only but ALSO needs elevation to see anything: a SYSTEM task registered by
# an admin carries an ACL that excludes normal accounts, so unelevated it is invisible, not
# merely unreadable. Unelevated, 'state' reports STATUS=unknown-needs-elevation (never 'absent').
# Adapted-in-spirit from David Ondrej's macOS caffeinate/LaunchAgent approach; original code.

[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Command = '',
    [Parameter(Position = 1)][string]$Seconds = '',
    [Parameter(Position = 2)][string]$Flags = 'ds',
    [switch]$AtStartup,
    [switch]$Start
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$TaskName = 'anti-sleep-keepawake'
$WorkerScript = Join-Path $PSScriptRoot 'anti-sleep.ps1'

function Test-Elevated {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Assert-Elevated([string]$Action) {
    if (-not (Test-Elevated)) {
        throw "'$Action' registers/controls a SYSTEM task and needs an ELEVATED shell. " +
              "Open 'Windows PowerShell (Admin)' and re-run."
    }
}

function Install-Task {
    Assert-Elevated 'install'
    if (-not (Test-Path $WorkerScript)) { throw "worker script not found: $WorkerScript" }
    if ($Seconds -notmatch '^\d+$' -or [int]$Seconds -lt 5) {
        throw "install needs SECONDS (integer >= 5). Example: install 10800"
    }
    if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
        throw "task '$TaskName' already exists; run 'remove' first to replace it."
    }

    # The action runs the EXISTING worker in timer mode. Duration is baked in here.
    $argline = "-NoProfile -ExecutionPolicy Bypass -File `"$WorkerScript`" __worker timer $Seconds $Flags"
    $action  = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $argline

    # Pitfall guard: Task Scheduler defaults would sabotage a keep-awake —
    #   - StopIfGoingOnBatteries / DisallowStartIfOnBatteries: kills it on a laptop/UPS blip
    #   - ExecutionTimeLimit default (3 days): caps long jobs
    # We disable those; the worker self-limits via its own timer, so no time cap here.
    $settings = New-ScheduledTaskSettingsSet `
        -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -StartWhenAvailable -MultipleInstances IgnoreNew `
        -ExecutionTimeLimit ([TimeSpan]::Zero)

    # SYSTEM principal (session 0) = survives logoff, no stored password.
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest

    $triggers = @()
    if ($AtStartup) {
        # Opt-in: re-assert on every boot. This makes the machine keep-awake for a fresh
        # SECONDS window after each reboot until you 'remove' — close to permanent; prefer
        # a power-plan setting if you truly want always-on.
        $triggers += New-ScheduledTaskTrigger -AtStartup
    }

    $reg = @{
        TaskName    = $TaskName
        Action      = $action
        Settings    = $settings
        Principal   = $principal
        Description = 'Durable anti-sleep: holds SYSTEM power assertion across logoff. Managed by anti-sleep-task.ps1.'
    }
    if ($triggers.Count -gt 0) { $reg.Trigger = $triggers }

    Register-ScheduledTask @reg | Out-Null
    Write-Output "STATUS=installed TASK=$TaskName SECONDS=$Seconds FLAGS=$Flags ATSTARTUP=$([bool]$AtStartup)"
    if ($Start) { Start-Task } else { Write-Output "Run '... start' to begin, then '... state' to confirm." }
}

function Start-Task {
    Assert-Elevated 'start'
    if (-not (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue)) {
        throw "task '$TaskName' is not installed; run 'install SECONDS' first."
    }
    Start-ScheduledTask -TaskName $TaskName
    Write-Output "STATUS=started TASK=$TaskName"
    Write-Output "Run '... state' in a separate call to confirm (STATE=Running + a SYSTEM power request)."
}

function Get-TaskState {
    $t = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if (-not $t) {
        # Do NOT report 'absent' from an unelevated shell. A SYSTEM task registered by an
        # admin inherits an ACL that excludes ordinary accounts: Get-ScheduledTask returns
        # nothing at all (not an access error), and C:\Windows\System32\Tasks\<name> reads
        # 'Access is denied'. "Cannot see it" is indistinguishable from "not installed"
        # unless we check elevation first — a false 'absent' here once sent us down a wrong
        # path entirely. (Verified 2026-07-28.)
        if (-not (Test-Elevated)) {
            Write-Output 'STATUS=unknown-needs-elevation'
            Write-Output "HINT=task '$TaskName' may exist and be running but is invisible to this account; re-run 'state' from an elevated shell."
            return
        }
        Write-Output 'STATUS=absent'; return
    }
    $info = Get-ScheduledTaskInfo -TaskName $TaskName
    Write-Output "STATUS=installed"
    Write-Output "STATE=$($t.State)"                       # Ready | Running | Disabled
    Write-Output "PRINCIPAL=$($t.Principal.UserId)"
    Write-Output "RUNLEVEL=$($t.Principal.RunLevel)"
    Write-Output "LAST_RUN=$($info.LastRunTime)"
    # LAST_RESULT can be STALE while STATE=Running: it may still hold the exit code of the
    # PREVIOUS instance (seen: 2147946720 = 0x800710E0, "the operator or administrator has
    # refused the request", i.e. an earlier instance was stopped). Judge liveness by STATE
    # and the SYSTEM assertion below, never by LAST_RESULT. (Verified 2026-07-28.)
    Write-Output "LAST_RESULT=$($info.LastTaskResult)"     # 0 = done, 267009 = running, else stale/prior run
    # Best-effort power evidence. 'powercfg /requests' needs elevation to show detail;
    # unelevated it prints an access-denied line, which we surface honestly.
    $req = try { (& powercfg /requests 2>&1 | Out-String) } catch { '' }
    if ($req -match 'requires administrator|denied|permission') {
        Write-Output "POWER_REQUESTS=needs-elevation-to-read"
    } elseif ($req -match '(?ms)SYSTEM:\s*\[(PROCESS|DRIVER)') {
        Write-Output "POWER_REQUESTS=SYSTEM-assertion-present"
    } else {
        Write-Output "POWER_REQUESTS=none-visible"
    }
}

function Remove-Task {
    Assert-Elevated 'remove'
    if (-not (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue)) {
        Write-Output "STATUS=absent"; return
    }
    Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    Write-Output "STATUS=removed TASK=$TaskName"
}

switch ($Command) {
    'install' { Install-Task }
    'start'   { Start-Task }
    'state'   { Get-TaskState }
    'remove'  { Remove-Task }
    default {
        Write-Output 'Usage: anti-sleep-task.ps1 {install SECONDS [flags] [-AtStartup] [-Start] | start | state | remove}'
        Write-Output "  install/start/remove need an ELEVATED shell; 'state' is read-only but"
        Write-Output "  also needs elevation to SEE a SYSTEM task (unelevated: unknown-needs-elevation)."
        Write-Output "  flags: 'ds' = display+system (default), 's' = system only."
    }
}
