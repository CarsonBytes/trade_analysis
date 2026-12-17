# Proving restart (IBKR_2FA_FLOOR_SPEC §2.3 R1, 2026-12-03).
#
# Why: each of the 7 IBKR-side token rejections on record ("security tokens ... expired
# (routinely)") hit the FIRST daily restart after a full login. A token that had already survived
# one restart was never rejected before Sunday. So an unplanned login really cost 1 touch plus about
# a 70% chance of a second touch at 05:45, followed by a dark day (Dec 2: dark 05:45 -> 20:34, 13 prompts
# to an empty desk).
#
# What: after every full login, Update-TouchLedger arms proving-restart.state.json (due login +
# 10 min). The watchdog dispatches this script when due. It waits for a safe moment:
#   - logged in;
#   - someone at the PC (input < 10 min);
#   - not US RTH and not the weekend hold;
#   - the 05:45 restart > 60 min away;
#   - fewer than 2 proving restarts in the last 24 h.
# Then it sends IBC's RESTART command. IBC sets the gateway's auto-restart time a minute ahead, so
# this is the same token reuse as the 05:45 restart. Outcomes:
#   accepted -> toast "token proven" (+ digest)
#   rejected -> toast + critical page + launch the login NOW, while the human is still here
# It expires (skip) 2 h after the login. The next daily restart is then the first one, as before.
#
# Exactly one instance (named mutex). Log: C:\IBC-Live\Logs\proving-restart.log (HKT).
#   -DryRun   decide and log, never send RESTART
#   -Arm      ON REQUEST: arm one proving restart for the latest full login, then run it
#
# OFF BY DEFAULT since 2026-12-17 (RETRO_2FA_TRADES_2026-12-17 A2): the "first restart" premise
# above was wrong (the token is tied to the network adapter the gateway saw at login), and the
# Dec 11 22:00 proving restart cost a US session. Nothing arms it automatically unless
# weekly-touch.json has "provingRestart": true. A state armed some other way is skipped here.
param([switch]$DryRun, [switch]$Arm)
$LogFile = 'C:\IBC-Live\Logs\proving-restart.log'
. 'D:\quant\scripts\windows\ibkr-common.ps1'
. 'D:\quant\scripts\windows\ib-api-handshake.ps1'
function Log($m) { Write-IbkrLog $LogFile $m }

$mx = New-Object System.Threading.Mutex($false, 'Local\IBKRProvingRestart')
$got = $false; try { $got = $mx.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $got = $true }
if (-not $got) { exit 3 }

function Test-LoginRunActive {
    [bool](Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -match 'ibkr-live-(login|autostart)\.ps1|weekly-touch\.ps1' })
}
function Get-RecentRuns([datetime]$Now) {
    @(Read-TouchLedger | Where-Object { $_.kind -eq 'proving-restart' -and $_.verdict -in 'accepted', 'rejected', 'transient', 'unknown' -and
        ($Now - [datetime]::ParseExact($_.hkt.Substring(0, 19), 'yyyy-MM-dd HH:mm:ss', $null)).TotalHours -lt 24 }).Count
}
function Finish($st, [string]$verdict, [string]$note) {
    $st.status = $(if ($verdict -eq 'skipped') { 'skipped' } else { 'done' })
    $st.verdict = $verdict; $st.note = $note
    if (-not $DryRun) {
        Save-ProvingState $st
        $hk = $(if ($st.sentHkt) { $st.sentHkt } else { (Get-HktNow).ToString('yyyy-MM-dd HH:mm:ss') })
        try {
            Add-LedgerEntry ([ordered]@{ id = ('proving:{0}' -f ([datetime]::ParseExact($hk, 'yyyy-MM-dd HH:mm:ss', $null)).ToString('yyyyMMddTHHmmss'))
                kind = 'proving-restart'; hkt = "$hk HKT"; verdict = $verdict; auth = $st.authHkt; authCause = $st.authCause; note = $note })
        } catch { Log "ledger write threw: $_" }
    }
    Log "=== $verdict -- $note"
    try { $mx.ReleaseMutex() } catch { }
    exit 0
}

if ($Arm) {
    $fa = @(Read-TouchLedger | Where-Object { $_.kind -eq 'full-auth' }) | Select-Object -Last 1
    $a = $null; if ($fa) { $a = Request-ProvingRestart @($fa) (Get-HktNow) -Force }
    if (-not $a) { Log 'ON REQUEST (-Arm): no full login in the ledger -- nothing to prove'; exit 1 }
    Log "ON REQUEST (-Arm): armed for the full login at $($a.authHkt) HKT"
}
$st = Read-ProvingState
if (-not $st -or $st.status -ne 'due') { Log "nothing armed (status=$($st.status)) -- exit"; exit 0 }
if (-not $st.forced -and -not (Test-ProvingEnabled)) {
    Finish $st 'skipped' 'proving restart is switched off (RETRO_2FA_TRADES_2026-12-17 A2) -- on request: proving-restart.ps1 -Arm'
}
Log "=== proving restart for the full login at $($st.authHkt) HKT (cause=$($st.authCause)); due $($st.dueHkt) HKT$(if ($DryRun) { ' [DRY RUN]' })"

# ---- wait for a safe moment ---------------------------------------------------------------
$arMin = Get-AutoRestartMinutes
$lastNote = ''
while ($true) {
    $now = Get-HktNow
    $hold = $false; try { $hold = (Get-WeeklyWindow $now).InHold } catch { }
    $logged = Test-IbApiHandshake -HostName '127.0.0.1' -Port 4001 -TimeoutSec 6
    $busy = (Test-LoginRunActive) -or ((Get-IbcState) -eq 'starting')
    $idle = Get-IdleSeconds
    $d = Get-ProvingDecision $now $st $logged ($idle -ge 0 -and $idle -le 600) $busy (Get-RecentRuns $now) $arMin $hold
    if ($d.Note -ne $lastNote) { Log ("{0}: {1} (idle {2:N0}s)" -f $d.Action, $d.Note, $idle); $lastNote = $d.Note }
    if ($d.Action -eq 'none') { Log 'disarmed meanwhile -- exit'; exit 0 }
    if ($d.Action -eq 'skip') { Finish $st 'skipped' $d.Note }
    if ($d.Action -eq 'run') { break }
    if ($DryRun) { Log '[DRY RUN] would keep waiting -- exit'; exit 0 }
    Start-Sleep -Seconds 30
    $st = Read-ProvingState
    if (-not $st) { exit 0 }
}
if ($DryRun) { Log '[DRY RUN] would send RESTART now -- exit, nothing changed'; exit 0 }

# ---- restart ---------------------------------------------------------------------------------
Show-IbkrToast 'IBKR: proving the new login' 'The LIVE gateway restarts once in about a minute to test its new token. Please stay at the PC for 3 minutes.'
Archive-IbcLogs 'proving' | Out-Null
Register-IbcLaunch 'proving-restart'
$sent = Get-HktNow
$st.status = 'running'; $st.sentHkt = $sent.ToString('yyyy-MM-dd HH:mm:ss'); Save-ProvingState $st
$r = Send-IbcCommand 'RESTART'
Log "RESTART sent: ok=$($r.Ok) reply='$($r.Reply)'"
if ($r.Reply -eq 'refused') {
    $st.sentHkt = ''
    Finish $st 'skipped' 'IBC command server not listening (config.ini CommandServerPort=7462 takes effect at the next IBC start)'
}
if (-not $r.Ok) { Finish $st 'failed' "IBC refused RESTART: $($r.Reply)" }

# ---- watch the outcome (IBC restarts at the next minute boundary; a token login takes ~10 s) --
$deadline = $sent.AddMinutes(8)
$verdict = ''
while ((Get-HktNow) -lt $deadline) {
    Start-Sleep -Seconds 5
    $lines = @(Get-Content $script:LauncherLog -ErrorAction SilentlyContinue)
    $v = @(Get-WarmVerdicts $lines | Where-Object { $_.Ts -and $_.Ts -ge $sent.AddSeconds(-5) }) | Select-Object -Last 1
    if (-not $v) { continue }
    if ($v.Verdict -eq 'rejected') { $verdict = 'rejected'; break }
    if ($v.Verdict -eq 'transient') { $verdict = 'transient'; break }
    $ibc = @(Get-Content (Get-IbcLogPath) -Tail 200 -ErrorAction SilentlyContinue)
    $done = @($ibc | Where-Object { $_ -match 'IBC: Login has completed' -and $_ -notmatch 'exiting via' } |
        Where-Object { $t = ConvertFrom-IbcStamp $_; $t -and $t -ge $sent })
    if ($done.Count -and (Test-IbApiHandshake -HostName '127.0.0.1' -Port 4001 -TimeoutSec 6)) { $verdict = 'accepted'; break }
}
$ar = (Select-String -Path (Get-IbcLogPath) -Pattern 'Setting auto-restart time to' -ErrorAction SilentlyContinue | Select-Object -Last 2 | ForEach-Object { $_.Line.Trim() }) -join ' | '
if ($ar) { Log "IBC auto-restart lines: $ar" }

switch ($verdict) {
    'accepted' {
        Show-IbkrToast 'IBKR: new login proven' 'The gateway restarted on its token. No further touch expected until the Sunday 20:35 touch.'
        Send-GatewayAlert 'error' 'gateway:proving' "Proving restart ACCEPTED (login $($st.authHkt) HKT, cause=$($st.authCause)) -- token good until Sunday"
        Finish $st 'accepted' 'IBKR accepted the restart token'
    }
    { $_ -in 'rejected', 'transient' } {
        $m = "IBKR rejected the new login's restart token ($verdict) -- touch the YubiKey NOW; the passkey prompt is starting"
        Show-IbkrToast 'IBKR: touch the YubiKey now' $m
        Send-GatewayAlert 'critical' 'gateway:proving' "LIVE: $m"
        try {
            Start-Process powershell.exe -WindowStyle Hidden -ArgumentList @(
                '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', 'D:\quant\scripts\windows\ibkr-live-login.ps1',
                '-Unattended', '-Reason', 'proving-rejected') -WorkingDirectory 'D:\quant' | Out-Null
            Log 'login launched (reason=proving-rejected)'
        } catch { Log "login launch threw: $_ -- the watchdog launches it after its 2-min grace" }
        Finish $st $verdict 'restart token rejected at the proving restart; touch requested while the human is present'
    }
    default {
        Send-GatewayAlert 'error' 'gateway:proving' "Proving restart: no verdict within 8 min (login $($st.authHkt) HKT) -- the watchdog handles any outage"
        Finish $st 'unknown' 'no TST verdict in launcher.log within 8 min of RESTART'
    }
}
