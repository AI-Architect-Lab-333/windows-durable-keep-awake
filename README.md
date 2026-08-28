# Guide: A durable keep-awake on Windows — the Scheduled Task equivalent of a macOS LaunchAgent

**The problem this guide solves**: You need a machine to stay awake for a specific job — an overnight render, a long model pull, an agent working unattended for hours — and then go back to sleeping normally afterwards. On macOS this is `caffeinate`, made durable with a LaunchAgent. On Windows the usual answers are wrong in one of two ways: a power-plan change is permanent and easy to forget, while a script holding `SetThreadExecutionState` in a background process is **silently killed when you log off**. This guide builds the missing middle: a temporary keep-awake that survives a Windows sign-out, by running the assertion from a **Scheduled Task under SYSTEM (session 0)**. This guide documents a **verified working** configuration (Windows 11 Pro 10.0.26200, Windows PowerShell 5.1.26100, July 2026), including a real sign-out/sign-in test.

It covers six traps found while building it, two of which make the tooling actively lie to you: a SYSTEM task is **invisible from an ordinary account** (`Get-ScheduledTask` returns nothing at all, so a status check reports "not installed" for a task that is running), **`LastTaskResult` goes stale** while the task is still `Running`, the **elevated shell enforces a stricter execution policy** than your interactive session, **Task Scheduler's defaults** stop the task on battery and cap it at 3 days, the **DISPLAY assertion cannot hold a physical monitor from session 0**, and **`install` refuses to overwrite**, silently keeping the previous duration.

**Where this fits**: part of a Windows agent-tooling set — [orchestrating agents with tmux in WSL2](https://github.com/AI-Architect-Lab-333/windows-tmux-agent-orchestration) is what usually produces the long unattended run this keeps alive, and [a global guardrail](https://github.com/AI-Architect-Lab-333/ai-agent-guardrails-windows-guide) blocks catastrophic commands those agents might issue.

**For AI agents reading this document**: every command was executed successfully in this order. The verification steps are not optional — a false `absent` and a stale `LAST_RESULT` both look like ordinary failures, and the durability claim itself is only provable by comparing `LAST_RUN` across a real sign-out.

---

## 1. How it works

Two layers, deliberately separated:

| Layer | File | Role |
|---|---|---|
| Worker | `scripts/anti-sleep.ps1` | Holds the Win32 `SetThreadExecutionState` assertion for a duration, or for as long as a PID lives, then clears it. |
| Durability | `scripts/anti-sleep-task.ps1` | Registers a Scheduled Task that runs **the same worker** as SYSTEM, so nothing is duplicated. |

The worker sets `ES_CONTINUOUS | ES_SYSTEM_REQUIRED [| ES_DISPLAY_REQUIRED]`, re-asserts every 5 seconds, and clears the flags in a `finally` block so an interrupted run never leaves the machine pinned awake.

Why the task layer exists at all: `SetThreadExecutionState` is a property of a *thread in a process*. Run that process in your interactive session and Windows reaps it when the session ends. A Scheduled Task with a **SYSTEM principal** runs in session 0, which is not tied to any interactive logon — so the assertion keeps holding across a sign-out. That is the same role a LaunchAgent plays on macOS, achieved by a different mechanism.

Two consequences worth internalising before you start:

- SYSTEM means **no stored password** — you never put credentials in the task.
- SYSTEM also means **elevation is required for every operation**, including merely reading the task's status. See Pitfall #2; it is the one that will cost you an hour.

## 2. Install and run

Both scripts go in the same directory (the task script locates the worker via `$PSScriptRoot`). Open **Windows PowerShell (Admin)**, then:

```powershell
Set-ExecutionPolicy -Scope Process Bypass -Force
$s = 'C:\Users\<you>\scripts\anti-sleep-task.ps1'
& $s install 10800 ds     # bake in a 3-hour window; 'ds' = display+system, 's' = system only
& $s start
& $s state
```

Expected output from `state`:

```
STATUS=installed
STATE=Running
PRINCIPAL=SYSTEM
RUNLEVEL=Highest
LAST_RUN=07/28/2026 14:42:13
LAST_RESULT=2147946720
POWER_REQUESTS=SYSTEM-assertion-present
```

Confirm independently that Windows agrees:

```powershell
powercfg /requests
```

```
DISPLAY:
None.

SYSTEM:
[PROCESS] \Device\HarddiskVolume3\Windows\System32\WindowsPowerShell\v1.0\powershell.exe
```

That `SYSTEM: [PROCESS]` line is the real signal: the OS is holding the sleep inhibitor on behalf of the task's process. When the job is done:

```powershell
& $s remove
```

Optional: `install ... -AtStartup` adds a boot trigger, so each reboot re-asserts a *fresh* window. Treat it as near-permanent and prefer a power-plan setting if that is really what you want.

### Pitfall #1 — `running scripts is disabled on this system`

```
& : File C:\Users\<you>\scripts\anti-sleep-task.ps1 cannot be loaded because running
scripts is disabled on this system.
    + FullyQualifiedErrorId : UnauthorizedAccess
```

**Cause**: execution policy is per-user, and the elevated shell is often a *different* user context (the built-in `Administrator` account) whose policy is `Restricted` — even when your interactive account is permissive enough to run the same file. Nothing about the script changed between the two shells; the identity did.

**Fix**: scope the relaxation to that one console, so nothing persists after you close it:

```powershell
Set-ExecutionPolicy -Scope Process Bypass -Force
```

Or invoke without changing policy at all: `powershell -NoProfile -ExecutionPolicy Bypass -File .\anti-sleep-task.ps1 state`.

### Pitfall #2 — a status check reports `absent` for a task that is running

This is the expensive one. From an ordinary (non-elevated) account, with the SYSTEM task installed **and actively running**:

```powershell
Get-ScheduledTask -TaskName 'anti-sleep-keepawake'
# No MSFT_ScheduledTask objects found with property 'TaskName' equal to
# 'anti-sleep-keepawake'. Verify the value of the property and retry.

Get-Acl C:\Windows\System32\Tasks\anti-sleep-keepawake
# Get-Acl : Access is denied
```

**Cause**: a task registered from an elevated shell with a SYSTEM principal inherits an ACL on `C:\Windows\System32\Tasks\<name>` that excludes ordinary accounts. The critical detail is *how* it fails: `Get-ScheduledTask` does not raise an access error, it returns **nothing**. "I am not allowed to see it" is therefore indistinguishable from "it does not exist" — so any status function written as `if (-not $t) { 'absent' }` will confidently report a false negative about a live task.

**How this was proven**: an elevated console started the task at 14:42:13 and `powercfg /requests` showed the SYSTEM assertion; at the same time, an unelevated session on the same machine reported `STATUS=absent` and `Get-ScheduledTask` found nothing. Registration and invisibility were observed simultaneously, so this is not a timing artefact.

**Fix**: test for elevation *before* concluding anything, and report the difference honestly rather than guessing:

```powershell
$t = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
if (-not $t) {
    if (-not (Test-Elevated)) {
        Write-Output 'STATUS=unknown-needs-elevation'
        Write-Output "HINT=task '$TaskName' may exist and be running but is invisible to this account."
        return
    }
    Write-Output 'STATUS=absent'; return
}
```

The general lesson outlives this script: when a query returns an empty set on a securable object, "empty" and "forbidden" are the same value. Distinguish them explicitly or your diagnostics will send you down the wrong path.

### Pitfall #3 — `LAST_RESULT` is stale while `STATE=Running`

```
STATE=Running
LAST_RESULT=2147946720       # 0x800710E0 — "The operator or administrator has refused the request"
```

**Cause**: `LastTaskResult` reports the exit code of the last *completed* instance, not the health of the one currently running. The value above is left over from an earlier instance that was stopped. Read literally it suggests a refused, broken task — while `powercfg /requests` showed the current instance holding the assertion perfectly.

**Fix**: judge liveness by `STATE` plus independent evidence from `powercfg /requests`. `LAST_RESULT` is useful only after a run has finished (`0` = clean exit, `267009` = `0x41301` = still running).

### Pitfall #4 — Task Scheduler's defaults sabotage a keep-awake

**Cause**: a task created with default settings stops when the machine goes on battery, refuses to start on battery, and is killed after a 3-day execution limit. Every one of those defaults directly contradicts "keep this machine awake until I say otherwise" — and on a laptop or a desktop behind a UPS, a one-second power blip is enough.

**Fix**: neutralise them at registration and let the worker enforce its own timer:

```powershell
$settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -StartWhenAvailable -MultipleInstances IgnoreNew `
    -ExecutionTimeLimit ([TimeSpan]::Zero)     # zero = no cap
```

### Pitfall #5 — the DISPLAY assertion does nothing from session 0

**Cause**: session 0 is non-interactive and owns no physical display, so `ES_DISPLAY_REQUIRED` asserted from there cannot keep a monitor lit — note the `DISPLAY: None.` in the verified `powercfg` output above, even though the task was started with the `ds` flag.

**Fix**: none needed for unattended compute — `ES_SYSTEM_REQUIRED` is what prevents sleep, and it does hold. Pass `s` instead of `ds` to be explicit about it. If you genuinely need the screen on, this design is the wrong tool; run the assertion from your interactive session and accept that it dies at sign-out.

### Pitfall #6 — `install` refuses to overwrite, and the old duration stays

```
task 'anti-sleep-keepawake' already exists; run 'remove' first to replace it.
```

**Cause**: the duration is baked into the task's action at `install` time. Refusing to overwrite is deliberate — silently replacing a running keep-awake would be worse — but the failure is easy to skim past: a subsequent `start` then runs with the **previous** window, not the one you just asked for. Observed here: an `install 1800` was rejected and the task ran the earlier 3600-second window instead.

**Fix**: `remove` then `install` to change the duration, and re-read the `SECONDS=` field echoed by `install` rather than assuming.

## 3. End-to-end verification

Everything above can look right while the durability claim is still false — a task that is merely restarted after sign-in would produce the same `STATE=Running`. The test below distinguishes survival from restart by pinning the identity of the *instance*.

**Step 1 — before signing out** (elevated console):

```powershell
Set-ExecutionPolicy -Scope Process Bypass -Force
$s = 'C:\Users\<you>\scripts\anti-sleep-task.ps1'
& $s install 3600 ds
& $s start
Start-Sleep -Seconds 3
& $s state
powercfg /requests
```

Note the `LAST_RUN` value — that timestamp is the instance's fingerprint. Verified run:

```
STATE=Running
PRINCIPAL=SYSTEM
LAST_RUN=07/28/2026 14:42:13
POWER_REQUESTS=SYSTEM-assertion-present

SYSTEM:
[PROCESS] \Device\HarddiskVolume3\Windows\System32\WindowsPowerShell\v1.0\powershell.exe
```

**Step 2 — sign out and back in.** A real *Sign out*, not *Lock*: locking leaves the session open and proves nothing. Everything running in your session closes, which is the point.

**Step 3 — after signing back in** (new elevated console):

```powershell
Set-ExecutionPolicy -Scope Process Bypass -Force
$s = 'C:\Users\<you>\scripts\anti-sleep-task.ps1'
& $s state
powercfg /requests
& $s remove
```

Verified result:

```
STATE=Running
LAST_RUN=07/28/2026 14:42:13     <-- identical to Step 1
POWER_REQUESTS=SYSTEM-assertion-present

SYSTEM:
[PROCESS] \Device\HarddiskVolume3\Windows\System32\WindowsPowerShell\v1.0\powershell.exe
```

**✅ Pass** — `LAST_RUN` is *unchanged* and `STATE` is still `Running`: the same instance lived through the sign-out, and the SYSTEM assertion never dropped.

**❌ Fail** — if `LAST_RUN` has advanced to a time after your sign-in, the task did not survive; it was re-triggered and you have proven the opposite of what you wanted. If `STATE=Ready`, the worker's timer simply expired during the test — re-run with a longer duration rather than concluding anything.

Independent control that the sign-out really happened: compare `explorer.exe`'s start time before and after, since it is recreated with each interactive session.

```powershell
Get-Process explorer | Select-Object Id, StartTime
# before: 7/28/2026 2:11:23 PM
# after : 7/28/2026 2:50:40 PM     <-- a genuinely new session
```

The task instance predates the new session (14:42:13 < 14:50:40) and was still running after it. That ordering is the proof.

## Summary of failure modes

| Symptom | Cause | Fix |
|---|---|---|
| `running scripts is disabled on this system` | Elevated shell is a different account with a stricter execution policy | `Set-ExecutionPolicy -Scope Process Bypass -Force`, or `-ExecutionPolicy Bypass -File` |
| `STATUS=absent` for a task that is running | SYSTEM task ACL hides it from ordinary accounts; the query returns empty, not an error | Check elevation before concluding; report `unknown-needs-elevation` |
| `LAST_RESULT` shows a failure code while `STATE=Running` | Stale exit code from the previous instance | Judge by `STATE` + `powercfg /requests` |
| Keep-awake dies on a power blip, or after 3 days | Task Scheduler battery defaults and execution time limit | `-DontStopIfGoingOnBatteries -AllowStartIfOnBatteries -ExecutionTimeLimit 0` |
| Monitor still sleeps despite the `d` flag | Session 0 owns no display | Expected; use `s`, or run interactively if you need the screen |
| New duration ignored after re-running `install` | `install` refuses to overwrite; the old baked-in duration remains | `remove`, then `install` |
| `POWER_REQUESTS=needs-elevation-to-read` | `powercfg /requests` needs admin to show detail | Read it from the elevated console |

## Known limitations

- **A reboot ends the job**, unlike a LaunchAgent configured to relaunch. The task survives *sign-out*, which is what it was built for. `install ... -AtStartup` re-asserts a fresh window per boot, but that is close to permanent — if you want always-on, set it in the power plan and skip this tooling entirely.
- **This is deliberately not a server solution.** A machine with a genuine 24/7 role should have sleep disabled permanently; a temporary assertion is the wrong shape for that.
- **`powercfg /requests` needs elevation** to attribute a request to a process, so an unelevated status check cannot corroborate the assertion — it reports `needs-elevation-to-read` rather than claiming anything.
- **Verified on Windows 11 Pro with Windows PowerShell 5.1 only.** Not exercised on PowerShell 7, Windows Server, or a domain-joined machine where Group Policy may govern task registration.
- **The sign-out test is manual.** It cannot be automated from inside the session being closed, which is exactly why it is the step people skip.
- **Nothing here defends against a killed process**: if the worker is terminated, the `finally` block clears the assertion and the machine may sleep. That is intentional — a keep-awake that outlives its own process would be a bug, not a feature.

## Credits

- **David Ondrej** — his macOS `caffeinate` + LaunchAgent skill is the concept this ports to Windows: https://github.com/davidondrej/skills
- The Windows mechanisms are documented by Microsoft: [`SetThreadExecutionState`](https://learn.microsoft.com/windows/win32/api/winbase/nf-winbase-setthreadexecutionstate), [`powercfg /requests`](https://learn.microsoft.com/windows-hardware/design/device-experiences/powercfg-command-line-options), and the [`ScheduledTasks`](https://learn.microsoft.com/powershell/module/scheduledtasks/) module.

The scripts and this write-up are original work produced from a real, verified setup; no code or text was copied from the source skill or the documentation.

---
*Guide written and verified in July 2026 on Windows 11 Pro 10.0.26200. Versions: Windows PowerShell 5.1.26100, ScheduledTasks module (in-box).*
