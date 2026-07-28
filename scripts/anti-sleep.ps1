#Requires -Version 5.1
# anti-sleep (Windows) — keep the machine awake temporarily via SetThreadExecutionState.
# Subcommands: start SECONDS [flags] | start-pid PID [flags] | verify | status | stop
# flags: 'ds' = display+system (default), 's' = system only (display may sleep)
# Adapted from David Ondrej's macOS caffeinate skill.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$Label     = 'anti-sleep'
$StateDir  = Join-Path $env:LOCALAPPDATA 'anti-sleep'
$StateFile = Join-Path $StateDir 'state.json'

# SetThreadExecutionState flags
$ES_CONTINUOUS       = [Convert]::ToUInt32('80000000', 16)
$ES_SYSTEM_REQUIRED  = [uint32]1
$ES_DISPLAY_REQUIRED = [uint32]2

Add-Type -Name Power -Namespace AntiSleep -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("kernel32.dll", SetLastError = true)]
public static extern uint SetThreadExecutionState(uint esFlags);
'@

function Get-State {
    if (Test-Path $StateFile) {
        try { Get-Content $StateFile -Raw | ConvertFrom-Json } catch { $null }
    } else { $null }
}

function Get-Mask([string]$FlagStr) {
    $mask = $ES_CONTINUOUS
    if ($FlagStr -match 's') { $mask = $mask -bor $ES_SYSTEM_REQUIRED }
    if ($FlagStr -match 'd') { $mask = $mask -bor $ES_DISPLAY_REQUIRED }
    return $mask
}

function Invoke-Worker([string]$Mode, [string]$Target, [string]$FlagStr) {
    $mask = Get-Mask $FlagStr
    [AntiSleep.Power]::SetThreadExecutionState($mask) | Out-Null
    try {
        if ($Mode -eq 'timer') {
            $end = (Get-Date).AddSeconds([int]$Target)
            while ((Get-Date) -lt $end) {
                Start-Sleep -Seconds 5
                [AntiSleep.Power]::SetThreadExecutionState($mask) | Out-Null   # re-assert (harmless)
            }
        } else {   # pid mode
            while (Get-Process -Id ([int]$Target) -ErrorAction SilentlyContinue) {
                Start-Sleep -Seconds 5
            }
        }
    } finally {
        [AntiSleep.Power]::SetThreadExecutionState($ES_CONTINUOUS) | Out-Null   # clear assertions
    }
}

function Start-AntiSleep([string]$Mode, [string]$Target, [string]$FlagStr) {
    New-Item -ItemType Directory -Force -Path $StateDir | Out-Null
    $st = Get-State
    if ($st -and (Get-Process -Id $st.pid -ErrorAction SilentlyContinue)) {
        throw "anti-sleep already running as PID $($st.pid); inspect or stop it before replacing."
    }
    $exe = (Get-Process -Id $PID).Path
    if (-not $exe) { $exe = 'powershell.exe' }
    $p = Start-Process -FilePath $exe -PassThru -WindowStyle Hidden -ArgumentList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath,
        '__worker', $Mode, $Target, $FlagStr
    )
    $expires = if ($Mode -eq 'timer') { (Get-Date).AddSeconds([int]$Target).ToString('o') } else { '' }
    [pscustomobject]@{
        label = $Label; mode = $Mode; target = $Target; flags = $FlagStr
        pid = $p.Id; start = (Get-Date).ToString('o'); expires = $expires
    } | ConvertTo-Json | Set-Content -Path $StateFile -Encoding utf8
    Write-Output "STATUS=started PID=$($p.Id) MODE=$Mode TARGET=$Target FLAGS=$FlagStr"
    Write-Output "Run 'anti-sleep.ps1 verify' in a separate call to confirm."
}

# Returns a status object ONLY — no console output — so callers can both print it
# and branch on it without the display lines polluting the pipeline / a boolean test.
function Get-Report {
    $st = Get-State
    if (-not $st) { return [pscustomobject]@{ status = 'stopped' } }
    if (Get-Process -Id $st.pid -ErrorAction SilentlyContinue) {
        $req = try { (& powercfg /requests 2>$null | Out-String) } catch { '' }
        $assert = if ($req -match '(?ms)SYSTEM:\s*\[') { 'active' } else { 'unknown' }
        return [pscustomobject]@{
            status = 'running'; pid = $st.pid; flags = $st.flags; mode = $st.mode
            expires = $st.expires; target = $st.target; assertions = $assert
        }
    }
    if ($st.mode -eq 'timer' -and $st.expires -and ((Get-Date) -ge [datetime]$st.expires)) {
        return [pscustomobject]@{ status = 'expired'; expired_at = $st.expires }
    }
    return [pscustomobject]@{ status = 'failed'; expected_pid = $st.pid }
}

function Write-Report($r) {
    switch ($r.status) {
        'running' {
            Write-Output 'STATUS=running'
            Write-Output "PID=$($r.pid)"
            Write-Output "FLAGS=$($r.flags)"
            if ($r.mode -eq 'timer') { Write-Output "EXPIRES=$($r.expires)" } else { Write-Output "UNTIL_PID=$($r.target)" }
            Write-Output "ASSERTIONS=$($r.assertions)"
        }
        'expired' { Write-Output 'STATUS=expired'; Write-Output "EXPIRED_AT=$($r.expired_at)" }
        'failed'  { Write-Output 'STATUS=failed'; Write-Output "EXPECTED_PID=$($r.expected_pid)" }
        default   { Write-Output 'STATUS=stopped' }
    }
}

function Stop-AntiSleep {
    $st = Get-State
    if ($st) { Get-Process -Id $st.pid -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue }
    Remove-Item $StateFile -ErrorAction SilentlyContinue
    Write-Output 'STATUS=stopped'
}

$cmd = if ($args.Count -ge 1) { [string]$args[0] } else { '' }
switch ($cmd) {
    'start' {
        $secs = [int]$args[1]
        if ($secs -lt 5) { throw 'duration must be an integer of at least 5 seconds' }
        $flags = if ($args.Count -ge 3 -and $args[2]) { [string]$args[2] } else { 'ds' }
        Start-AntiSleep 'timer' "$secs" $flags
    }
    'start-pid' {
        $tp = [int]$args[1]
        if (-not (Get-Process -Id $tp -ErrorAction SilentlyContinue)) { throw "target PID $tp is not running" }
        $flags = if ($args.Count -ge 3 -and $args[2]) { [string]$args[2] } else { 'ds' }
        Start-AntiSleep 'pid' "$tp" $flags
    }
    'verify' { $r = Get-Report; Write-Report $r; if ($r.status -ne 'running') { exit 1 } }
    'status' { Write-Report (Get-Report) }
    'stop'   { Stop-AntiSleep }
    '__worker' {
        $wflags = if ($args.Count -ge 4 -and $args[3]) { [string]$args[3] } else { 'ds' }
        Invoke-Worker ([string]$args[1]) ([string]$args[2]) $wflags
    }
    default {
        Write-Output 'Usage: anti-sleep.ps1 {start SECONDS [flags] | start-pid PID [flags] | verify | status | stop}'
        Write-Output "flags: 'ds' = display+system (default), 's' = system only"
    }
}
