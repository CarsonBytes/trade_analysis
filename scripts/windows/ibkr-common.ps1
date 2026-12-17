# Shared helpers for the LIVE gateway scripts (IBKR_WEEKLY_2FA_SPEC, 2026-11-21).
# Dot-source it:  . 'D:\quant\scripts\windows\ibkr-common.ps1'
#
# CLOCK RULE: everything here is HKT (UTC+8, no DST), computed from UTC. It NEVER uses the
# Windows local clock. The box's timezone was changed 4 times by tzutil between Nov 4 and
# Nov 21 (HKT -> EST -> HKT -> PST -> EST). Every local-clock rule moved with it: IBC's cold
# restart fired Monday 12:30 HKT, and the observe/verify scripts misdetected their phase.
# The user decided (2026-11-21): display and logs stay in HKT.
#
# Tests inject a clock with $global:IbkrNowOverride (a [datetime] in HKT).

$script:IbkrLogDir   = 'C:\IBC-Live\Logs'
# The IBC log name embeds the IBC and Gateway versions (IBC-<ibc>_GATEWAY-<major>_.txt), so it
# is derived from StartGateway.bat's TWS_MAJOR_VRSN and C:\IBC-Live\version instead of being
# hardcoded: the 2026-11-25 upgrade 1047 -> 1051 (1047 desupported 2026-12-15) would otherwise
# leave every login/state check reading a stale 1047 log.
function Get-GatewayMajorVersion {
    $m = Select-String -Path 'C:\IBC-Live\StartGateway.bat' -Pattern '^\s*set\s+TWS_MAJOR_VRSN=(\d+)' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($m) { return $m.Matches[0].Groups[1].Value }
    return '1051'
}
function Get-IbcLogPath {
    # IBC 3.24.2 appends the launch weekday (IBC-3.24.2_GATEWAY-1051_WEDNESDAY.txt; 3.24.0 left it
    # empty), so the current log is the NEWEST file for this IBC + Gateway version. Resolved on
    # every call, never cached: the long-running watchdog must follow the next day's launch.
    $ibc = '3.24.2'
    $x = Get-Content 'C:\IBC-Live\version' -TotalCount 1 -ErrorAction SilentlyContinue
    if ($x -and $x.Trim()) { $ibc = $x.Trim() }
    $v = Get-GatewayMajorVersion
    $f = Get-ChildItem 'C:\IBC-Live\Logs' -Filter "IBC-${ibc}_GATEWAY-${v}_*.txt" -File -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($f) { return $f.FullName }
    return "C:\IBC-Live\Logs\IBC-${ibc}_GATEWAY-${v}_.txt"
}
$script:IbcLogFile   = Get-IbcLogPath
$script:LauncherLog  = 'C:\Jts-Live\launcher.log'
$script:LedgerFile   = 'C:\IBC-Live\Logs\touch-ledger.jsonl'
$script:LaunchFile   = 'C:\IBC-Live\Logs\ibc-launches.txt'
$script:WeeklyCfg    = 'C:\IBC-Live\weekly-touch.json'
$script:WeeklyState  = 'C:\IBC-Live\Logs\weekly-touch.state.json'
$script:DownState    = 'C:\IBC-Live\Logs\gateway-down.state.json'

# ---------------------------------------------------------------- clock + logging
function Get-HktNow {
    if ($global:IbkrNowOverride) { return [datetime]$global:IbkrNowOverride }
    return [DateTime]::SpecifyKind([DateTime]::UtcNow.AddHours(8), 'Unspecified')
}
function ConvertTo-Hkt([datetime]$dt) {
    # Any [datetime] carrying Kind Local/Utc -> HKT wall clock.
    return [DateTime]::SpecifyKind($dt.ToUniversalTime().AddHours(8), 'Unspecified')
}
function Format-Hkt([datetime]$dt) { return $dt.ToString('yyyy-MM-dd HH:mm:ss') + ' HKT' }
function Write-IbkrLog([string]$File, [string]$Msg) {
    try { ('{0} {1}' -f (Format-Hkt (Get-HktNow)), $Msg) | Add-Content -Path $File -Encoding UTF8 } catch { }
}

# ---------------------------------------------------------------- alerts
function Send-GatewayAlert([string]$Level, [string]$Key, [string]$Msg) {
    # Same channel as watchdog.ps1: gateway-push.sh <level> <key> <msg>. Best effort.
    if ($global:IbkrNoPush) { return }
    try {
        $m = "$Msg".Replace('\', '/')
        & wsl.exe -d Ubuntu -- bash /home/cap/quant/scripts/gateway-push.sh "$Level" "$Key" "$m" 2>$null | Out-Null
    } catch { }
}
function Show-IbkrToast([string]$Title, [string]$Text) {
    if ($global:IbkrNoPush) { return }
    try {
        Start-Process powershell.exe -WindowStyle Hidden -ArgumentList @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', 'D:\quant\scripts\windows\toast.ps1',
            '-Title', ('"{0}"' -f $Title), '-Text', ('"{0}"' -f $Text)) | Out-Null
    } catch { }
}

# ---------------------------------------------------------------- IBC process + logs
function Get-IbcLiveProcs {
    Get-CimInstance Win32_Process -Filter "Name='java.exe' OR Name='cmd.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -match 'IBC-Live' }
}
# IBC command server (IBKR_2FA_FLOOR_SPEC §2.3; config.ini CommandServerPort=7462,
# BindAddress=127.0.0.1). Replies are 'OK ...' / 'ERROR ...' lines (INFO lines are suppressed by
# SuppressInfoMessages=yes). Returns Ok, Reply ('refused' = no command server listening).
$script:IbcCmdPort = 7462
function Send-IbcCommand([string]$Command, [int]$TimeoutSec = 10, [int]$Port = $script:IbcCmdPort) {
    $r = [pscustomobject]@{ Ok = $false; Reply = '' }
    $c = New-Object System.Net.Sockets.TcpClient
    try {
        $ar = $c.BeginConnect('127.0.0.1', $Port, $null, $null)
        if (-not $ar.AsyncWaitHandle.WaitOne(3000) -or -not $c.Connected) { $r.Reply = 'refused'; return $r }
        $c.EndConnect($ar)
        $s = $c.GetStream()
        $b = [Text.Encoding]::ASCII.GetBytes("$Command`r`n"); $s.Write($b, 0, $b.Length); $s.Flush()
        $buf = New-Object byte[] 4096; $txt = ''; $t0 = [DateTime]::UtcNow
        while (([DateTime]::UtcNow - $t0).TotalSeconds -lt $TimeoutSec) {
            if ($s.DataAvailable) {
                $n = $s.Read($buf, 0, $buf.Length); if ($n -le 0) { break }
                $txt += [Text.Encoding]::ASCII.GetString($buf, 0, $n)
                if ($txt -match '(?m)^(OK|ERROR)\b.*$') { break }
            } else { Start-Sleep -Milliseconds 100 }
        }
        $r.Reply = $txt.Trim()
        $r.Ok = ($txt -match '(?m)^OK\b')
        try { $e = [Text.Encoding]::ASCII.GetBytes("EXIT`r`n"); $s.Write($e, 0, $e.Length) } catch { }
    } catch {
        $r.Reply = $(if ($_.Exception.Message -match 'refused|actively') { 'refused' } else { "error: $($_.Exception.Message)" })
    } finally { $c.Close() }
    return $r
}
function Stop-IbcLive([switch]$Force, [int]$GraceSec = 60) {
    # R2 (IBKR_2FA_FLOOR_SPEC §2.3): a TIDY STOP first. IBC exits through the gateway's own
    # File > Close, which logs the session off at IBKR. A kill leaves IBKR holding a session nobody
    # ended; hypothesis H5 is that such a session later voids the NEXT login's restart token
    # (6 of 7 token rejections followed an unclean end). If no command server is listening,
    # or the processes outlive the grace, fall back to the kill.
    # Kill the whole cmd tree: IBC's own restart loop relaunches the gateway if only java dies.
    $script:LastStopHow = 'nothing-running'
    if (-not (Get-IbcLiveProcs)) { return }
    $script:LastStopHow = 'killed'
    if (-not $Force) {
        $r = Send-IbcCommand 'STOP'
        if ($r.Reply -ne 'refused' -and $r.Reply -notmatch '^error') {
            $t0 = [DateTime]::UtcNow
            while (([DateTime]::UtcNow - $t0).TotalSeconds -lt $GraceSec -and (Get-IbcLiveProcs | Where-Object { $_.Name -eq 'java.exe' })) { Start-Sleep -Seconds 2 }
            if (-not (Get-IbcLiveProcs | Where-Object { $_.Name -eq 'java.exe' })) { $script:LastStopHow = 'tidy' }
            else { $script:LastStopHow = "tidy-timeout ($($r.Reply))" }
        } else { $script:LastStopHow = "killed (command server: $($r.Reply))" }
    }
    foreach ($p in (Get-IbcLiveProcs | Where-Object { $_.Name -eq 'cmd.exe' })) { taskkill /PID $p.ProcessId /T /F 2>$null | Out-Null }
    foreach ($p in (Get-IbcLiveProcs)) { Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue }
}
function Archive-IbcLogs([string]$Tag) {
    # IBC's log and launcher.log are OVERWRITTEN at every launch. Call this RIGHT BEFORE a
    # launch (not at script start): the Nov 20 session died during a 2.5h modal wait and its
    # log was overwritten unarchived. Folder names are HKT. Dedup: <120s since the last one.
    try {
        $root = Join-Path $script:IbkrLogDir 'archived'
        $newest = Get-ChildItem $root -Directory -ErrorAction SilentlyContinue |
            Sort-Object CreationTimeUtc -Descending | Select-Object -First 1
        if ($newest -and ([DateTime]::UtcNow - $newest.CreationTimeUtc).TotalSeconds -lt 120) { return $newest.FullName }
        $dest = Join-Path $root ('{0}_{1}' -f (Get-HktNow).ToString('yyyyMMdd_HHmmss'), $Tag)
        New-Item -ItemType Directory -Force -Path $dest | Out-Null
        Copy-Item (Get-IbcLogPath) -Destination $dest -Force -ErrorAction SilentlyContinue
        Copy-Item $script:LauncherLog -Destination $dest -Force -ErrorAction SilentlyContinue
        return $dest
    } catch { return $null }
}

# Parse "yyyy-MM-dd HH:mm:ss:fff" (IBC) or "yyyy-MM-dd HH:mm:ss.fff" (launcher). IBC's
# post-start lines are written in the gateway's clock (Asia/Shanghai = HKT, jts.ini); since
# 2026-11-21 the JVM is also pinned with -Duser.timezone=Asia/Hong_Kong (ibgateway.vmoptions).
function ConvertFrom-IbcStamp([string]$Line) {
    if ($Line -match '^(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d)') {
        return [datetime]::ParseExact($Matches[1], 'yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)
    }
    return $null
}

# Classify the CURRENT IBC-Live instance for the unattended login decision.
#   none              no IBC-Live process
#   prompt-pending    a 'Second Factor Authentication' window is open -> adopt it
#   starting          java started < 5 min ago, no auth outcome yet -> wait, do NOT kill
#   token-rejected    IBKR refused the saved token ("security tokens ... expired") -> relogin now
#   transient         "Server disconnected, please try again" -> relogin now (token is gone)
#   logged-out        2FA timed out / IBKR "Re-login is required" / LOGGED_OUT -> relogin now
#   unknown           anything else
# -IbcLines/-LauncherLines/-JavaAgeSec/-PromptOpen let tests feed archived logs.
function Get-IbcState {
    param([string[]]$IbcLines, [string[]]$LauncherLines, [double]$JavaAgeSec = -1, [int]$PromptOpen = -1, [int]$ProcCount = -1)
    if ($ProcCount -lt 0) { $ProcCount = @(Get-IbcLiveProcs).Count }
    if ($ProcCount -eq 0) { return 'none' }
    if ($PromptOpen -lt 0) {
        $PromptOpen = 0
        try { if ([IbkrWin]::Find('Second Factor Authentication') -ne [IntPtr]::Zero) { $PromptOpen = 1 } } catch { }
    }
    if ($PromptOpen -eq 1) { return 'prompt-pending' }
    if ($null -eq $IbcLines) { $IbcLines = @(Get-Content (Get-IbcLogPath) -Tail 400 -ErrorAction SilentlyContinue) }
    if ($null -eq $LauncherLines) { $LauncherLines = @(Get-Content $script:LauncherLog -Tail 1500 -ErrorAction SilentlyContinue) }
    # launcher.log is rewritten per JVM start, so its whole tail belongs to the current JVM.
    $lastStart = -1
    for ($i = 0; $i -lt $LauncherLines.Count; $i++) { if ($LauncherLines[$i] -match 'NS_AUTH_START') { $lastStart = $i } }
    if ($lastStart -ge 0) {
        for ($i = $lastStart; $i -lt $LauncherLines.Count; $i++) {
            if ($LauncherLines[$i] -match 'Authorization failed: .*security tokens') { return 'token-rejected' }
            if ($LauncherLines[$i] -match 'Authorization failed: Server disconnected') { return 'transient' }
        }
    }
    # IBC log: look at the latest session (after the last Starting Gateway / Re-starting session)
    $s = 0
    for ($i = 0; $i -lt $IbcLines.Count; $i++) { if ($IbcLines[$i] -match 'IBC: Starting Gateway|IBC: Re-starting session') { $s = $i } }
    $tail = if ($IbcLines.Count) { $IbcLines[$s..($IbcLines.Count - 1)] } else { @() }
    $lastLogin = -1; $lastOut = -1
    for ($i = 0; $i -lt $tail.Count; $i++) {
        $l = $tail[$i]
        if ($l -match 'IBC: Login has completed' -and $l -notmatch 'exiting via') { $lastLogin = $i }
        if ($l -match 'Re-login after second factor authentication timeout|Re-login is required|LoginState is LOGGED_OUT|Too many failed login attempts') { $lastOut = $i }
    }
    if ($lastOut -gt $lastLogin) {
        # A fresh JVM always passes through LOGGED_OUT before authenticating; it is only
        # "logged out" for real once it is older than the start-up window.
        if ($JavaAgeSec -lt 0) { $JavaAgeSec = Get-IbcJavaAgeSec }
        if ($JavaAgeSec -ge 0 -and $JavaAgeSec -lt 300 -and ($tail -join "`n") -notmatch 'Re-login after second factor|Too many failed|Re-login is required') { return 'starting' }
        return 'logged-out'
    }
    if ($JavaAgeSec -lt 0) { $JavaAgeSec = Get-IbcJavaAgeSec }
    if ($JavaAgeSec -ge 0 -and $JavaAgeSec -lt 300 -and $lastLogin -lt 0) { return 'starting' }
    return 'unknown'
}
function Get-IbcJavaAgeSec {
    $j = Get-CimInstance Win32_Process -Filter "Name='java.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -match 'IBC-Live' } | Sort-Object CreationDate -Descending | Select-Object -First 1
    if (-not $j) { return -1 }
    return ([DateTime]::UtcNow - $j.CreationDate.ToUniversalTime()).TotalSeconds
}
# Why did the gateway go down? Recorded by the watchdog at the moment it notices, so the
# ledger can name the trigger of the full auth that follows.
function Get-IbcDownCause {
    $st = Get-IbcState
    switch ($st) {
        'none' {
            $tail = @(Get-Content (Get-IbcLogPath) -Tail 60 -ErrorAction SilentlyContinue) -join "`n"
            if ($tail -match 'IBKR Gateway; event=Closing') { return 'gateway-closed' }
            return 'no-process'
        }
        'logged-out' {
            $tail = @(Get-Content (Get-IbcLogPath) -Tail 400 -ErrorAction SilentlyContinue) -join "`n"
            if ($tail -match 'Re-login is required') { return 'ibkr-relogin' }
            return 'logged-out'
        }
        default { return $st }
    }
}

# ---------------------------------------------------------------- login lock + throttle
function Enter-LoginLock {
    # ONE login run per box: watchdog, autostart, weekly touch and the desktop shortcut all
    # take this. Nov 6 / Nov 19 / Nov 21: autostart + watchdog logins overlapped.
    $m = New-Object System.Threading.Mutex($false, 'Local\IBKRLiveLogin')
    try { if ($m.WaitOne(0)) { return $m } } catch [System.Threading.AbandonedMutexException] { return $m }
    return $null
}
function Test-LaunchBudget([int]$Max = 3, [int]$WindowMin = 30) {
    # Nov 19: 7 IBC launches in 22 min -> IBKR "Too many failed login attempts".
    $cut = [DateTime]::UtcNow.AddMinutes(-$WindowMin)
    $n = @(Get-Content $script:LaunchFile -ErrorAction SilentlyContinue | Where-Object {
        try { [DateTime]::Parse($_.Split(' ')[0], $null, 'RoundtripKind').ToUniversalTime() -gt $cut } catch { $false } }).Count
    return ($n -lt $Max)
}
function Register-IbcLaunch([string]$Who) {
    try { ('{0} {1} {2}' -f [DateTime]::UtcNow.ToString('o'), (Format-Hkt (Get-HktNow)).Replace(' ', 'T'), $Who) |
            Add-Content -Path $script:LaunchFile -Encoding UTF8 } catch { }
}

# ---------------------------------------------------------------- weekly window (HKT)
function Get-WeeklyConfig {
    $c = [ordered]@{ touchDay = 'Sunday'; touchTime = '20:35'; reminderMin = 10
        holdStartDay = 'Saturday'; holdStartTime = '06:00'; boundaryTime = '14:00'
        reportDay = 'Monday'; reportTime = '09:00'
        # RETRO_2FA_2026-11-24 F3/F4: gateway-down pages -- one per incident, re-page only at
        # these HKT checkpoints; no prompt and no page inside the quiet window (US market shut).
        quietStart = '05:00'; quietEnd = '08:00'; repageAt = '08:00,12:00,18:00,21:30'
        # RETRO_2FA_TRADES_2026-12-17 A2: the proving restart is OFF unless this is true.
        provingRestart = $false
        # A1 adapter guard: warn after adapterWarnMin minutes on another adapter than the login's
        # (never inside adapterQuietStart..End); after a reboot wait up to bootVpnWaitSec for the VPN.
        adapterWarnMin = 10; adapterQuietStart = '23:00'; adapterQuietEnd = '08:00'; bootVpnWaitSec = 180
        vpnAdapterPattern = 'TAP-Windows|OpenVPN|WireGuard|Wintun|Surfshark|VPN'
        vpnClientPattern = '^(OpenVPNConnect|openvpn-gui|Surfshark|wireguard)$' }
    if (Test-Path $script:WeeklyCfg) {
        try {
            $j = Get-Content $script:WeeklyCfg -Raw | ConvertFrom-Json
            foreach ($k in @($c.Keys)) { if ($null -ne $j.$k -and "$($j.$k)" -ne '') { $c[$k] = $j.$k } }
        } catch { }
    }
    return $c
}
function Get-DayInWeek([datetime]$Now, [string]$Day, [string]$Time) {
    # Weeks run Monday 00:00 -> Sunday 24:00 HKT. Returns $Day/$Time inside the week of $Now.
    $dow = [int]$Now.DayOfWeek; if ($dow -eq 0) { $dow = 7 }          # Mon=1..Sun=7
    $mon = $Now.Date.AddDays(1 - $dow)
    $t = [int][DayOfWeek]$Day; if ($t -eq 0) { $t = 7 }
    $hm = $Time.Split(':')
    return $mon.AddDays($t - 1).AddHours([int]$hm[0]).AddMinutes([int]$hm[1])
}
function Get-WeeklyWindow([datetime]$Now = (Get-HktNow)) {
    $c = Get-WeeklyConfig
    $touch = Get-DayInWeek $Now $c.touchDay $c.touchTime
    $hold = Get-DayInWeek $Now $c.holdStartDay $c.holdStartTime
    $boundary = Get-DayInWeek $Now $c.touchDay $c.boundaryTime
    $report = Get-DayInWeek $Now $c.reportDay $c.reportTime
    # The IBKR boundary that governs $Now: this week's Sunday 14:00 if passed, else last week's.
    $govBoundary = if ($Now -ge $boundary) { $boundary } else { $boundary.AddDays(-7) }
    return [pscustomobject]@{
        Now = $Now; Touch = $touch; Reminder = $touch.AddMinutes(-[int]$c.reminderMin)
        HoldStart = $hold; Boundary = $boundary; GoverningBoundary = $govBoundary; Report = $report
        WeekKey = $touch.ToString('yyyy-MM-dd')
        InHold = ($Now -ge $hold -and $Now -lt $touch)
    }
}
function Read-WeeklyState {
    if (Test-Path $script:WeeklyState) { try { return (Get-Content $script:WeeklyState -Raw | ConvertFrom-Json) } catch { } }
    return [pscustomobject]@{ reminderWeek = ''; touchWeek = ''; touchLaunchedAt = ''; reportWeek = '' }
}
function Save-WeeklyState($State) { $State | ConvertTo-Json | Set-Content -Path $script:WeeklyState -Encoding UTF8 }
# Which weekly phase is due now (or ''), for the watchdog to dispatch. Catch-up semantics:
# a phase stays due until done, within a bounded window (machine off at the exact minute).
function Get-DueWeeklyPhase([datetime]$Now = (Get-HktNow), $State = (Read-WeeklyState)) {
    $w = Get-WeeklyWindow $Now
    if ($Now -ge $w.Report -and $Now -lt $w.Report.AddHours(12) -and $State.reportWeek -ne $w.Report.ToString('yyyy-MM-dd')) { return 'report' }
    if ($Now -ge $w.Touch -and $Now -lt $w.Touch.AddHours(3) -and $State.touchWeek -ne $w.WeekKey) { return 'touch' }
    if ($Now -ge $w.Reminder -and $Now -lt $w.Touch -and $State.reminderWeek -ne $w.WeekKey) { return 'reminder' }
    return ''
}
# When weekly-touch.ps1 last paged/launched (HKT), so the watchdog does not page the same incident twice.
function Get-WeeklyPagedAt {
    $st = Read-WeeklyState
    if ($st.touchLaunchedAt) { try { return [datetime]::ParseExact("$($st.touchLaunchedAt)", 'yyyy-MM-dd HH:mm:ss', $null) } catch { } }
    return $null
}

# ---------------------------------------------------------------- gateway-down policy (F2-F4)
# RETRO_2FA_2026-11-24: Sun 20:35 the YubiKey was not plugged in. The watchdog relaunched a login
# that could not work every hour for 24 h, each with 2 critical pages (~20 overnight, cap hit),
# and nothing noticed when the key was finally inserted. Then the 05:45 token was rejected and
# the 05:47 prompt went to a sleeping user. Policy now:
#   F2  key absent  -> no login launch; page once; poll the key every cycle; launch the moment
#                      it appears (a human is at the PC: even in the quiet window, no page).
#   F3  pages       -> one per down incident, then only when a repageAt checkpoint is crossed.
#                      Re-prompts (login launches) keep their cadence but no longer page.
#   F4  quiet window-> quietStart..quietEnd HKT: no prompt, no page. The first checkpoint
#                      (08:00) then brings one prompt + one page if still down.
# Tests inject the key with $global:IbkrKeyOverride or env IBKR_TEST_KEY ('0'/'1').
function Test-YubiKeyPresent {
    if ($null -ne $global:IbkrKeyOverride) { return [bool]$global:IbkrKeyOverride }
    if ($env:IBKR_TEST_KEY -in '0', '1') { return ($env:IBKR_TEST_KEY -eq '1') }
    return [bool](Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue | Where-Object { $_.InstanceId -match '^USB\\VID_1050' } | Select-Object -First 1)
}
function ConvertTo-DayMinutes([string]$Hm) { $p = "$Hm".Trim().Split(':'); return [int]$p[0] * 60 + [int]$p[1] }
function Test-QuietWindow([datetime]$Now = (Get-HktNow), $Cfg = (Get-WeeklyConfig)) {
    $m = $Now.Hour * 60 + $Now.Minute
    $s = ConvertTo-DayMinutes $Cfg.quietStart; $e = ConvertTo-DayMinutes $Cfg.quietEnd
    if ($s -eq $e) { return $false }
    if ($s -lt $e) { return ($m -ge $s -and $m -lt $e) }
    return ($m -ge $s -or $m -lt $e)   # window wraps midnight
}
# True when a repageAt checkpoint (HKT HH:mm list) lies in ($Since, $Now].
function Test-RepageDue([datetime]$Since, [datetime]$Now = (Get-HktNow), $Cfg = (Get-WeeklyConfig)) {
    foreach ($hm in @("$($Cfg.repageAt)" -split '[,; ]+' | Where-Object { $_ })) {
        $mins = ConvertTo-DayMinutes $hm
        for ($d = $Since.Date; $d -le $Now.Date; $d = $d.AddDays(1)) {
            $c = $d.AddMinutes($mins)
            if ($c -gt $Since -and $c -le $Now) { return $true }
        }
    }
    return $false
}
# One call per watchdog cycle while the LIVE gateway is down past grace and NOT in the weekend
# hold. Pure (no I/O); the watchdog performs the side effects.
#   KeyPresent  YubiKey present now           KeyWait   key was seen absent in this incident
#   PagedAt     HKT of this incident's last page ($null = none yet)
#   PromptDue   the re-prompt cadence allows a login launch now   LoginBusy  a login run is active
# Returns Launch / Page / Kind (down|checkpoint|nokey|key-inserted) / KeyWait / Ack (treat as
# paged: a human is present) / Quiet / Note (log line; the caller logs it when it changes).
#   Present     someone is at the PC (P1-a, IBKR_2FA_FLOOR_SPEC §2.5; RETRO_RELOGIN_2026-12-04 S2):
#               the session is NOT locked and the keyboard/mouse was used in the last 2 min. Dec 2:
#               13 prompts went to an empty desk; a prompt now starts only when someone is there.
#   AwaitReplug (S2/S3) this incident's auto-prompts got nowhere (2 prompts, or 1 whose passkey
#               dialog never appeared): no more auto-prompts. Only an explicit signal starts the
#               next one: a YubiKey (re)insert (KeyWait, also a fast replug) or the desktop
#               shortcut. Checkpoint pages say "replug the YubiKey" (Kind 'replug').
#   GapOk       (S3) at least 30 min since this incident's last auto-launch.
# S1 (RETRO_RELOGIN_2026-12-04): the quiet window is silent again -- no prompt and no page, even
# if someone seems present; only a key insert launches there. The Dec 3 "present user gets the
# prompt" exception made 25 launch decisions on Dec 4 05:46-07:56 (idle read 0 all morning).
function Get-GatewayDownAction([datetime]$Now, [bool]$KeyPresent, [bool]$KeyWait, $PagedAt, [bool]$PromptDue, [bool]$LoginBusy, $Cfg = (Get-WeeklyConfig), [bool]$Present = $true, [bool]$AwaitReplug = $false, [bool]$GapOk = $true) {
    $quiet = Test-QuietWindow $Now $Cfg
    $pageDue = (-not $quiet) -and ($null -eq $PagedAt -or (Test-RepageDue ([datetime]$PagedAt) $Now $Cfg))
    $r = [pscustomobject]@{ Launch = $false; Page = $false; Kind = ''; KeyWait = $KeyWait; Ack = $false; Quiet = $quiet; Note = ''; Present = $Present }
    if (-not $KeyPresent) {
        $r.KeyWait = $true
        $r.Note = 'YubiKey NOT plugged in -- no login launched; polling for the key, the login starts when it is inserted'
        if ($quiet) { $r.Note += " (quiet window: no page until $($Cfg.quietEnd))" }
        if ($pageDue) { $r.Page = $true; $r.Kind = 'nokey' }
        return $r
    }
    if ($KeyWait) {
        $r.KeyWait = $false; $r.Kind = 'key-inserted'; $r.Ack = $true
        if ($LoginBusy) { $r.Note = 'YubiKey inserted; a login run is already in progress' }
        else { $r.Launch = $true; $r.Note = 'YubiKey inserted -- launching the login now' }
        return $r
    }
    if ($quiet) {
        $r.Note = "quiet window $($Cfg.quietStart)-$($Cfg.quietEnd) HKT (US market shut) -- no prompt, no page until $($Cfg.quietEnd) (replug the YubiKey to log in now)"
        return $r
    }
    if ($AwaitReplug) {
        if ($pageDue) { $r.Page = $true; $r.Kind = 'replug' }
        $r.Note = 'auto-prompts got no touch -- waiting for a YubiKey replug (or the IBKR Live Login shortcut); no more auto-prompts this incident'
        return $r
    }
    if ($pageDue) { $r.Page = $true; $r.Kind = $(if ($null -eq $PagedAt) { 'down' } else { 'checkpoint' }) }
    if ($LoginBusy) { $r.Note = 'login run still in progress (human may be fetching the key) -- waiting' }
    elseif (-not $Present) { $r.Note = 'nobody at the PC (locked, or no keyboard/mouse input for 2+ min) -- no prompt; it starts when someone unlocks/uses the PC or replugs the YubiKey' }
    elseif (-not $GapOk) { $r.Note = 'last auto-prompt under 30 min ago -- waiting (S3)' }
    elseif ($PromptDue -or $r.Page) { $r.Launch = $true }
    return $r
}
# S2: the incident stops auto-prompting once its prompts got nowhere. $AutoPrompts = watchdog
# auto-launches this incident (key-insert launches excluded); $NoDialog = the passkey helper
# logged "no Security dialog" since the first of them (the screen was locked/asleep/off, so
# nobody could touch).
function Test-AwaitReplug([int]$AutoPrompts, [bool]$NoDialog) {
    return ($AutoPrompts -ge 2) -or ($AutoPrompts -ge 1 -and $NoDialog)
}
# True when passkey-helper.log has "no Security dialog" stamped at/after $SinceHkt. Only HKT-stamped
# lines count (S4, 2026-12-04); older lines were Windows local time (EST) and are ignored.
function Test-HelperNoDialogSince([datetime]$SinceHkt, [string[]]$Lines) {
    if (-not $PSBoundParameters.ContainsKey('Lines')) { $Lines = @(Get-Content 'C:\IBC-Live\Logs\passkey-helper.log' -Tail 200 -ErrorAction SilentlyContinue) }
    foreach ($l in $Lines) {
        if ($l -notmatch '^(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d) HKT .*no Security dialog') { continue }
        try { if ([datetime]::ParseExact($Matches[1], 'yyyy-MM-dd HH:mm:ss', $null) -ge $SinceHkt) { return $true } } catch { }
    }
    return $false
}
# A YubiKey replug, even one faster than the 20 s poll, changes the device's last-arrival time.
# Returns '' when no key is present or the property is unreadable.
function Get-YubiKeyArrival {
    if ($null -ne $global:IbkrKeyArrivalOverride) { return "$global:IbkrKeyArrivalOverride" }
    try {
        $k = Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue | Where-Object { $_.InstanceId -match '^USB\\VID_1050' } | Select-Object -First 1
        if (-not $k) { return '' }
        $d = (Get-PnpDeviceProperty -InstanceId $k.InstanceId -KeyName DEVPKEY_Device_LastArrivalDate -ErrorAction Stop).Data
        return ('{0}|{1}' -f $k.InstanceId, ([datetime]$d).ToUniversalTime().ToString('o'))
    } catch { return '' }
}

# ---------------------------------------------------------------- presence (P1-a)
if (-not ('IbkrIdle' -as [type])) {
Add-Type @"
using System; using System.Runtime.InteropServices;
public class IbkrIdle {
 [StructLayout(LayoutKind.Sequential)] struct LII { public uint cbSize; public uint dwTime; }
 [DllImport("user32.dll")] static extern bool GetLastInputInfo(ref LII p);
 // Seconds since the last keyboard/mouse input in THIS desktop session; -1 when unknown
 // (no interactive session, e.g. a task with nobody signed in).
 public static double Seconds() { LII l = new LII(); l.cbSize = (uint)Marshal.SizeOf(l);
  if (!GetLastInputInfo(ref l)) return -1; return unchecked((uint)Environment.TickCount - l.dwTime) / 1000.0; } }
"@
}
function Get-IdleSeconds {
    if ($null -ne $global:IbkrIdleOverride) { return [double]$global:IbkrIdleOverride }
    try { return [IbkrIdle]::Seconds() } catch { return -1 }
}
# S2: a locked session is never "present" -- the passkey dialog cannot appear on the lock screen.
# LogonUI.exe runs in this session while it is locked. Dec 4: idle read 0.0 s all morning (RustDesk,
# a Steam controller or the 8 kHz mouse), so idle alone said "present" to a locked PC for 3 h.
function Test-SessionLocked {
    if ($null -ne $global:IbkrLockedOverride) { return [bool]$global:IbkrLockedOverride }
    try {
        $sid = (Get-Process -Id $PID).SessionId
        return [bool](Get-Process LogonUI -ErrorAction SilentlyContinue | Where-Object { $_.SessionId -eq $sid })
    } catch { return $false }
}
function Test-UserPresent([int]$MaxIdleSec = 120) {
    if (Test-SessionLocked) { return $false }
    $s = Get-IdleSeconds
    return ($s -ge 0 -and $s -le $MaxIdleSec)
}

# ---------------------------------------------------------------- proving restart (R1)
# OFF since 2026-12-17 (RETRO_2FA_TRADES_2026-12-17 A2). The premise below was wrong: a restart
# token is rejected when the network adapter differs from the login's (VPN on/off), not because
# it is the first restart. A proving restart cannot repair that, and on Fri Dec 11 22:00 it ended
# a working session 30 min before the US open. The code stays; it runs only on request
# (proving-restart.ps1 -Arm) or with weekly-touch.json "provingRestart": true.
#
# IBKR_2FA_FLOOR_SPEC §2.3. Every IBKR-side token rejection on record hit the FIRST daily restart
# after a full login; a token that survived one restart always lasted to Sunday. So after every
# full login, while the human who just touched is still at the PC, restart the gateway once
# through IBC's RESTART (the gateway's own auto-restart path, same token reuse as 05:45):
#   accepted -> the risky first restart is behind us; 05:45 becomes the safe second one
#   rejected -> the unavoidable extra touch happens NOW, not at 05:45 + a dark day
$script:ProvingState = 'C:\IBC-Live\Logs\proving-restart.state.json'
$script:ProvingDelayMin = 10
$script:ProvingExpireMin = 120
function Read-ProvingState {
    if (Test-Path $script:ProvingState) { try { return (Get-Content $script:ProvingState -Raw | ConvertFrom-Json) } catch { } }
    return $null
}
function Save-ProvingState($State) { $State | ConvertTo-Json | Set-Content -Path $script:ProvingState -Encoding UTF8 }
function Get-AutoRestartMinutes {
    # config.ini AutoRestartTime=05:45 AM -> minutes after midnight in the gateway clock (HKT)
    $m = Select-String -Path 'C:\IBC-Live\config.ini' -Pattern '^AutoRestartTime=(.+)$' -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $m) { return -1 }
    try { $t = [datetime]::ParseExact($m.Matches[0].Groups[1].Value.Trim(), 'hh:mm tt', [Globalization.CultureInfo]::InvariantCulture); return $t.Hour * 60 + $t.Minute } catch { return -1 }
}
function Test-UsRth([datetime]$T) {
    # $T is HKT. US regular hours 09:30-16:00 New York time, Mon-Fri, DST-aware (5 min margin).
    # Most unplanned logins land 21:xx HKT, BEFORE the 22:30 winter open, so a fixed
    # "21:30 HKT" window would have blocked the very cases this exists for (Nov 23, Dec 1).
    try {
        $tz = [TimeZoneInfo]::FindSystemTimeZoneById('Eastern Standard Time')
        $et = [TimeZoneInfo]::ConvertTimeFromUtc([DateTime]::SpecifyKind($T.AddHours(-8), 'Utc'), $tz)
    } catch { return $true }   # unknown -> treat as market hours (wait), never restart blind
    $dow = [int]$et.DayOfWeek; $hm = $et.Hour * 60 + $et.Minute
    return ($dow -ge 1 -and $dow -le 5 -and $hm -ge 9 * 60 + 25 -and $hm -lt 16 * 60 + 5)
}
# Called with Update-TouchLedger's new entries: a fresh full auth (< 6 h old) arms one proving
# restart. Returns the armed state or $null.
function Test-ProvingEnabled($Cfg = (Get-WeeklyConfig)) { return ("$($Cfg.provingRestart)" -in 'True', '1') }
# -Force = on request: arms whatever the config says and however old the login is (due now).
function Request-ProvingRestart($Entries, [datetime]$Now = (Get-HktNow), [switch]$Force, $Cfg = (Get-WeeklyConfig)) {
    if (-not $Force -and -not (Test-ProvingEnabled $Cfg)) { return $null }
    $fa = @($Entries | Where-Object { $_.kind -eq 'full-auth' }) | Select-Object -Last 1
    if (-not $fa) { return $null }
    $ts = [datetime]::ParseExact($fa.hkt.Substring(0, 19), 'yyyy-MM-dd HH:mm:ss', $null)
    if (-not $Force -and ($Now - $ts).TotalHours -gt 6) { return $null }
    $due = $ts.AddMinutes($script:ProvingDelayMin)
    if ($Force -and $due -lt $Now) { $due = $Now }
    $st = [pscustomobject]@{ authHkt = $ts.ToString('yyyy-MM-dd HH:mm:ss'); authCause = "$($fa.cause)"
        dueHkt = $due.ToString('yyyy-MM-dd HH:mm:ss'); status = 'due'; forced = [bool]$Force
        note = ''; sentHkt = ''; verdict = '' }
    try { Save-ProvingState $st } catch { }
    return $st
}
function Test-ProvingDue([datetime]$Now = (Get-HktNow), $State = (Read-ProvingState)) {
    if (-not $State -or $State.status -ne 'due') { return $false }
    try { return ($Now -ge [datetime]::ParseExact($State.dueHkt, 'yyyy-MM-dd HH:mm:ss', $null)) } catch { return $false }
}
# Pure decision for one look at a due proving restart. Action: none | wait | skip | run.
#   LoggedIn   API handshake OK     Present  input within 10 min     Busy  a login run / IBC start
#   RecentRuns proving restarts actually sent in the last 24 h        ArMin AutoRestartTime (min)
function Get-ProvingDecision([datetime]$Now, $State, [bool]$LoggedIn, [bool]$Present, [bool]$Busy, [int]$RecentRuns, [int]$ArMin, [bool]$InHold) {
    $d = [pscustomobject]@{ Action = 'none'; Note = '' }
    if (-not $State -or $State.status -ne 'due') { return $d }
    $due = [datetime]::ParseExact($State.dueHkt, 'yyyy-MM-dd HH:mm:ss', $null)
    if ($Now -lt $due) { $d.Action = 'wait'; $d.Note = "due at $($State.dueHkt) HKT"; return $d }
    if ($Now -gt $due.AddMinutes($script:ProvingExpireMin)) { $d.Action = 'skip'; $d.Note = "expired: no safe moment within $($script:ProvingExpireMin) min of the login -- the next daily restart is the first one"; return $d }
    if ($InHold) { $d.Action = 'skip'; $d.Note = 'weekend hold -- IBKR resets the session on Sunday anyway'; return $d }
    if ($RecentRuns -ge 2) { $d.Action = 'skip'; $d.Note = 'cap: 2 proving restarts in the last 24 h already'; return $d }
    if ($ArMin -ge 0) {
        $nowMin = $Now.Hour * 60 + $Now.Minute
        $until = ($ArMin - $nowMin + 1440) % 1440
        if ($until -lt 60) { $d.Action = 'skip'; $d.Note = "the daily restart is $until min away -- it does the job"; return $d }
    }
    if (Test-UsRth $Now) { $d.Action = 'wait'; $d.Note = 'US market hours -- not restarting the gateway now'; return $d }
    if (-not $LoggedIn) { $d.Action = 'wait'; $d.Note = 'gateway not logged in (yet) -- waiting'; return $d }
    if ($Busy) { $d.Action = 'wait'; $d.Note = 'a login run or IBC start is in progress -- waiting'; return $d }
    if (-not $Present) { $d.Action = 'wait'; $d.Note = 'nobody at the PC (no input for 10+ min) -- waiting so a rejection can be touched at once'; return $d }
    $d.Action = 'run'; $d.Note = 'running the proving restart'
    return $d
}

# ---------------------------------------------------------------- adapter guard (A1)
# RETRO_2FA_TRADES_2026-12-17 §2 / §5 A1. IBKR ties the restart token to the MAC of the network
# adapter the gateway's own connection to IBKR leaves through. launcher.log shows it at every start:
#   Updating machine info [connectionAddress=/10.8.0.6]...
#   MACNetworkInfo created <77c3ae94|00:FF:0F:2A:DD:62|10.8.0.6>.            (every start)
#   Converting SOFT token to TST [..prefix=77c3ae94|00:FF:0F:2A:DD:62TST]    (full login)
#   Converting TST token to SOFT [..prefix=77c3ae94|00:FF:0F:2A:DD:62ST]     (restart accepted)
# With the OpenVPN tunnel up that adapter is the TAP adapter, otherwise Wi-Fi. Of 27 restarts
# Nov 23 -> Dec 17: 17/17 on the login's adapter were accepted, 10/10 on another were rejected.
# The guard (1) records the adapter of every login and restart, (2) waits for the VPN after a
# reboot before the gateway starts, (3) warns once when the route to IBKR has left the login's
# adapter for adapterWarnMin minutes, (4) writes it all to the touch ledger.
$script:AdapterState = 'C:\IBC-Live\Logs\adapter-guard.state.json'
$script:PeerIpCache = ''
$script:PeerIpAt = [datetime]::MinValue
function ConvertTo-MacKey([string]$Mac) {
    $h = ("$Mac" -replace '[^0-9A-Fa-f]', '').ToUpper()
    if ($h.Length -ne 12) { return '' }
    return (@(0, 2, 4, 6, 8, 10 | ForEach-Object { $h.Substring($_, 2) }) -join ':')
}
# Mac, Name, Desc, IfIndex, Up for every adapter Windows knows. Tests: $global:IbkrAdapterTableOverride.
function Get-AdapterTable {
    if ($null -ne $global:IbkrAdapterTableOverride) { return @($global:IbkrAdapterTableOverride) }
    @(Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object { $_.MacAddress } | ForEach-Object {
        [pscustomobject]@{ Mac = (ConvertTo-MacKey $_.MacAddress); Name = $_.Name; Desc = $_.InterfaceDescription; IfIndex = [int]$_.ifIndex; Up = ($_.Status -eq 'Up') } })
}
# 'VPN' | 'Wi-Fi' | 'Ethernet' | 'other' | 'unknown' (ASCII only: it goes into pushes).
function Get-AdapterLabel([string]$Mac, $Table = (Get-AdapterTable), $Cfg = (Get-WeeklyConfig)) {
    $k = ConvertTo-MacKey $Mac
    if (-not $k) { return 'unknown' }
    $a = @($Table | Where-Object { $_.Mac -eq $k }) | Select-Object -First 1
    if (-not $a) { return 'other' }
    if ($a.Desc -match "$($Cfg.vpnAdapterPattern)") { return 'VPN' }
    if ($a.Desc -match 'Hyper-V|Virtual|Loopback') { return 'other' }
    if ($a.Desc -match 'Wi-?Fi|Wireless|WLAN|802\.11') { return 'Wi-Fi' }
    if ($a.Desc -match 'Ethernet|GbE|Gigabit|PCIe') { return 'Ethernet' }
    return 'other'
}
function Format-Adapter([string]$Mac, $Table = (Get-AdapterTable), $Cfg = (Get-WeeklyConfig)) {
    $k = ConvertTo-MacKey $Mac
    if (-not $k) { return 'unknown' }
    return ('{0} ({1})' -f (Get-AdapterLabel $k $Table $Cfg), $k)
}
# What the gateway itself reported. Kind: start (every start) | login (new token) | restart-ok.
function Get-LauncherAdapterEvents([string[]]$Lines) {
    $out = @()
    foreach ($l in $Lines) {
        if ($l -notmatch 'MACNetworkInfo created|Converting (SOFT|TST) token') { continue }
        $ts = ConvertFrom-IbcStamp $l
        if (-not $ts) { continue }
        if ($l -match 'MACNetworkInfo created <[^|>]*\|([0-9A-Fa-f:]{17})\|([^>]*)>') {
            $out += [pscustomobject]@{ Ts = $ts; Kind = 'start'; Mac = (ConvertTo-MacKey $Matches[1]); Ip = $Matches[2] }
        } elseif ($l -match 'Converting SOFT token to TST \[.*\|([0-9A-Fa-f:]{17})TST\]') {
            $out += [pscustomobject]@{ Ts = $ts; Kind = 'login'; Mac = (ConvertTo-MacKey $Matches[1]); Ip = '' }
        } elseif ($l -match 'Converting TST token to SOFT \[.*\|([0-9A-Fa-f:]{17})ST\]') {
            $out += [pscustomobject]@{ Ts = $ts; Kind = 'restart-ok'; Mac = (ConvertTo-MacKey $Matches[1]); Ip = '' }
        }
    }
    return $out
}
# State: tokenMac/tokenHkt/tokenKind = the adapter the CURRENT restart token is tied to (last full
# login or accepted restart); prevToken* = the one before; usualMac/usualHkt = adapter of the last
# ACCEPTED restart (what this PC normally runs on at 05:45).
function Read-AdapterState {
    if (Test-Path $script:AdapterState) { try { return (Get-Content $script:AdapterState -Raw | ConvertFrom-Json) } catch { } }
    return $null
}
function Update-AdapterState([string[]]$LauncherLines) {
    $st = Read-AdapterState
    if ($null -eq $LauncherLines) {
        if ($st) { $LauncherLines = @(Get-Content $script:LauncherLog -ErrorAction SilentlyContinue) }
        else {
            # first run: seed from the gateway's dated logs too (launcher.yyyymmdd.log)
            $LauncherLines = @(Get-ChildItem (Split-Path $script:LauncherLog) -Filter 'launcher*.log' -File -ErrorAction SilentlyContinue |
                Sort-Object LastWriteTime | ForEach-Object { Get-Content $_.FullName -ErrorAction SilentlyContinue })
        }
    }
    $s = [ordered]@{ tokenMac = ''; tokenHkt = ''; tokenKind = ''; prevTokenMac = ''; prevTokenHkt = ''; usualMac = ''; usualHkt = '' }
    if ($st) { foreach ($k in @($s.Keys)) { if ($null -ne $st.$k) { $s[$k] = "$($st.$k)" } } }
    $changed = $false
    foreach ($ev in @(Get-LauncherAdapterEvents $LauncherLines | Where-Object { $_.Kind -ne 'start' -and $_.Mac } | Sort-Object Ts)) {
        $hk = $ev.Ts.ToString('yyyy-MM-dd HH:mm:ss')
        if ($hk -le $s.tokenHkt) { continue }
        if ($s.tokenMac) { $s.prevTokenMac = $s.tokenMac; $s.prevTokenHkt = $s.tokenHkt }
        $s.tokenMac = $ev.Mac; $s.tokenHkt = $hk; $s.tokenKind = $ev.Kind
        if ($ev.Kind -eq 'restart-ok') { $s.usualMac = $ev.Mac; $s.usualHkt = $hk }
        $changed = $true
    }
    if ($changed) { try { $s | ConvertTo-Json | Set-Content -Path $script:AdapterState -Encoding UTF8 } catch { } }
    return [pscustomobject]$s
}
# The adapter a restart token was tied to at time $T (the last login / accepted restart before it).
function Get-TokenAdapterAt([datetime]$T, $Events, $State = (Read-AdapterState)) {
    $e = @($Events | Where-Object { $_.Kind -ne 'start' -and $_.Mac -and $_.Ts -lt $T } | Sort-Object Ts) | Select-Object -Last 1
    if ($e) { return $e.Mac }
    if ($State) {
        $hk = $T.ToString('yyyy-MM-dd HH:mm:ss')
        if ($State.tokenHkt -and "$($State.tokenHkt)" -lt $hk) { return "$($State.tokenMac)" }
        if ($State.prevTokenHkt -and "$($State.prevTokenHkt)" -lt $hk) { return "$($State.prevTokenMac)" }
    }
    return ''
}
function Get-IbkrPeerHost {
    $m = Select-String -Path 'C:\Jts-Live\jts.ini' -Pattern '^Peer=([^:\s]+)' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($m) { return $m.Matches[0].Groups[1].Value }
    return 'hdc1.ibllc.com'
}
# The adapter Windows would route a connection to IBKR's login server through RIGHT NOW -- the one
# the gateway would report if it (re)started this minute. Mac = '' when there is no route / no
# answer. The server's address is looked up at most every 6 h. Tests: $global:IbkrRouteAdapterOverride.
function Get-RouteAdapter {
    if ($null -ne $global:IbkrRouteAdapterOverride) { return $global:IbkrRouteAdapterOverride }
    $r = [pscustomobject]@{ Mac = ''; Ip = ''; IfIndex = -1; Peer = '' }
    try {
        if (-not $script:PeerIpCache -or ([DateTime]::UtcNow - $script:PeerIpAt).TotalHours -ge 6) {
            try {
                $ip = [System.Net.Dns]::GetHostAddresses((Get-IbkrPeerHost)) | Where-Object { $_.AddressFamily -eq 'InterNetwork' } | Select-Object -First 1
                if ($ip) { $script:PeerIpCache = $ip.IPAddressToString; $script:PeerIpAt = [DateTime]::UtcNow }
            } catch { }
        }
        if (-not $script:PeerIpCache) { return $r }
        $r.Peer = $script:PeerIpCache
        $f = @(Find-NetRoute -RemoteIPAddress $script:PeerIpCache -ErrorAction Stop)
        $a = $f | Where-Object { $_.PSObject.Properties['IPAddress'] -and $_.IPAddress } | Select-Object -First 1
        if (-not $a) { return $r }
        $r.Ip = "$($a.IPAddress)"; $r.IfIndex = [int]$a.InterfaceIndex
        $ad = @(Get-AdapterTable | Where-Object { $_.IfIndex -eq $r.IfIndex }) | Select-Object -First 1
        if ($ad) { $r.Mac = $ad.Mac }
    } catch { }
    return $r
}
function Test-AdapterQuiet([datetime]$Now = (Get-HktNow), $Cfg = (Get-WeeklyConfig)) {
    $m = $Now.Hour * 60 + $Now.Minute
    $s = ConvertTo-DayMinutes $Cfg.adapterQuietStart; $e = ConvertTo-DayMinutes $Cfg.adapterQuietEnd
    if ($s -eq $e) { return $false }
    if ($s -lt $e) { return ($m -ge $s -and $m -lt $e) }
    return ($m -ge $s -or $m -lt $e)
}
# Pure decision for one look by the watchdog while the gateway is logged in.
#   TokenMac  adapter the restart token is tied to      NowMac  adapter the route to IBKR uses now
#   Inc       this incident so far: Since, Recorded, Pushed, LastPushAt (all may be $null/$false)
# State: unknown (no reading: change nothing) | ok | mismatch.  Record = write the ledger line now;
# Push = send the one warning now; Restored = a recorded incident just ended.
function Get-AdapterGuardAction([datetime]$Now, [string]$TokenMac, [string]$NowMac, $Inc, $Cfg = (Get-WeeklyConfig), [bool]$InHold = $false) {
    $d = [pscustomobject]@{ State = 'unknown'; Since = $Inc.Since; Minutes = 0; Record = $false; Push = $false; Restored = $false }
    $t = ConvertTo-MacKey $TokenMac; $n = ConvertTo-MacKey $NowMac
    if (-not $t -or -not $n) { return $d }
    if ($d.Since) { $d.Minutes = [int][math]::Floor(($Now - [datetime]$d.Since).TotalMinutes) }
    if ($t -eq $n) {
        $d.State = 'ok'
        if ($d.Since) { $d.Restored = [bool]$Inc.Recorded; $d.Since = $null }
        return $d
    }
    $d.State = 'mismatch'
    if (-not $d.Since) { $d.Since = $Now; $d.Minutes = 0 }
    if ($d.Minutes -ge [int]$Cfg.adapterWarnMin) {
        if (-not $Inc.Recorded) { $d.Record = $true }
        $gap = (-not $Inc.LastPushAt) -or (($Now - [datetime]$Inc.LastPushAt).TotalHours -ge 3)
        if (-not $Inc.Pushed -and -not $InHold -and $gap -and -not (Test-AdapterQuiet $Now $Cfg)) { $d.Push = $true }
    }
    return $d
}
# The warning text. $ArMin = AutoRestartTime in minutes after midnight (-1 unknown).
function Get-AdapterMismatchText([string]$TokenLabel, [string]$NowLabel, [string]$TokenHkt, [int]$ArMin = -1) {
    $at = if ($ArMin -ge 0) { '{0:00}:{1:00}' -f [math]::Floor($ArMin / 60), ($ArMin % 60) } else { 'next daily' }
    $when = if ($TokenHkt) { " (login $TokenHkt HKT)" } else { '' }
    if ($TokenLabel -eq 'VPN' -and $NowLabel -ne 'VPN') {
        return "LIVE gateway: the VPN is OFF, but the gateway logged in with it ON$when. The $at restart will need a YubiKey touch unless the VPN is back on before then."
    }
    if ($NowLabel -eq 'VPN' -and $TokenLabel -ne 'VPN') {
        return "LIVE gateway: the VPN is ON, but the gateway logged in with it OFF$when. The $at restart will need a YubiKey touch unless the VPN is off again at that time."
    }
    return "LIVE gateway: the network changed from $TokenLabel to $NowLabel since the login$when. The $at restart will need a YubiKey touch unless it is back on $TokenLabel before then."
}
# An incident left open in the ledger (the watchdog restarted in the middle of one).
function Get-AdapterIncidentFromLedger($Ledger = (Read-TouchLedger)) {
    $inc = @{ Since = $null; Recorded = $false; Pushed = $false; LastPushAt = $null }
    $rows = @($Ledger | Where-Object { $_.kind -in 'adapter-mismatch', 'adapter-end' })
    $lastPush = @($rows | Where-Object { $_.kind -eq 'adapter-mismatch' -and $_.pushed }) | Select-Object -Last 1
    if ($lastPush) { try { $inc.LastPushAt = [datetime]::ParseExact($lastPush.hkt.Substring(0, 19), 'yyyy-MM-dd HH:mm:ss', $null) } catch { } }
    $last = $rows | Select-Object -Last 1
    if ($last -and $last.kind -eq 'adapter-mismatch' -and $last.sinceHkt) {
        try {
            $inc.Since = [datetime]::ParseExact("$($last.sinceHkt)".Substring(0, 19), 'yyyy-MM-dd HH:mm:ss', $null)
            $inc.Recorded = $true
            $inc.Pushed = [bool](@($rows | Where-Object { $_.kind -eq 'adapter-mismatch' -and $_.sinceHkt -eq $last.sinceHkt -and $_.pushed }).Count)
        } catch { }
    }
    return $inc
}
function Test-VpnClientRunning($Cfg = (Get-WeeklyConfig)) {
    if ($null -ne $global:IbkrVpnClientOverride) { return [bool]$global:IbkrVpnClientOverride }
    return [bool](Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -match "$($Cfg.vpnClientPattern)" } | Select-Object -First 1)
}
# Pure decision for the logon autostart (the reboot race: the gateway used to start ~60 s before
# OpenVPN Connect connected, so every reboot login was tied to Wi-Fi and its first restart failed).
#   RouteLabel  label of the adapter the route to IBKR uses now ('' / unknown = no network yet)
#   UsualLabel  label of the adapter of the last accepted restart ('' = not known)
function Get-BootVpnWait([int]$ElapsedSec, [string]$RouteLabel, [bool]$ClientRunning, [string]$UsualLabel, [int]$MaxSec = 180) {
    $d = [pscustomobject]@{ Go = $true; Note = '' }
    if ($MaxSec -le 0) { $d.Note = 'not waiting for the VPN (bootVpnWaitSec = 0)'; return $d }
    if ($RouteLabel -eq 'VPN') { $d.Note = "the VPN is up (${ElapsedSec}s)"; return $d }
    $net = ($RouteLabel -and $RouteLabel -ne 'unknown')
    $max = $MaxSec
    if ($UsualLabel -and $UsualLabel -notin 'VPN', 'unknown') { $max = [math]::Min($MaxSec, 90) }
    if ($net -and -not $ClientRunning -and $ElapsedSec -ge 45) { $d.Note = "no VPN client is running after ${ElapsedSec}s -- logging in on $RouteLabel"; return $d }
    if ($ElapsedSec -ge $max) {
        $d.Note = "the VPN did not come up within ${max}s -- logging in on $(if ($net) { $RouteLabel } else { 'whatever network appears' }); the watchdog warns if the adapter changes later"
        return $d
    }
    $d.Go = $false
    $d.Note = "waiting for the VPN (up to ${max}s; now: $(if ($net) { $RouteLabel } else { 'no route to IBKR' }))"
    return $d
}

# ---------------------------------------------------------------- touch ledger
function Read-TouchLedger {
    @(Get-Content $script:LedgerFile -ErrorAction SilentlyContinue | ForEach-Object { try { $_ | ConvertFrom-Json } catch { } })
}
function Add-LedgerEntry($Entry) {
    ($Entry | ConvertTo-Json -Compress) | Add-Content -Path $script:LedgerFile -Encoding UTF8
}
# Full auths = IBC 'Second Factor Authentication initiated' followed by 'Login has completed'
# (no 'Starting Gateway' in between). Token logins = 'Login has completed' without it.
function Get-IbcAuthEvents([string[]]$Lines) {
    $out = @(); $pending = $false
    foreach ($l in $Lines) {
        if ($l -match 'IBC: Starting Gateway|IBC: Re-starting session') { $pending = $false; continue }
        if ($l -match 'IBC: Second Factor Authentication initiated') { $pending = $true; continue }
        if ($l -match 'IBC: Login has completed' -and $l -notmatch 'exiting via') {
            $ts = ConvertFrom-IbcStamp $l
            if ($ts) { $out += [pscustomobject]@{ Kind = $(if ($pending) { 'full-auth' } else { 'token-login' }); Ts = $ts } }
            $pending = $false
        }
    }
    return $out
}
function Get-WarmVerdicts([string[]]$Lines) {
    $out = @(); $cur = $null
    foreach ($l in $Lines) {
        if ($l -match 'NS_AUTH_START .*initialTokenType=TST') {
            if ($cur) { $out += $cur }
            $cur = [pscustomobject]@{ Ts = (ConvertFrom-IbcStamp $l); Verdict = 'accepted' }
        } elseif ($cur -and $l -match 'Authorization failed: .*security tokens') { $cur.Verdict = 'rejected'
        } elseif ($cur -and $l -match 'Authorization failed: Server disconnected') { $cur.Verdict = 'transient' }
    }
    if ($cur) { $out += $cur }
    return $out
}
function Get-FullAuthCause([datetime]$Ts) {
    # Ordered evidence; first match wins. All windows are relative to the login moment.
    $st = Read-WeeklyState
    if ($st.touchLaunchedAt) {
        try { $tl = [datetime]::Parse($st.touchLaunchedAt); if ($Ts -ge $tl -and ($Ts - $tl).TotalHours -lt 3) { return 'weekly-touch' } } catch { }
    }
    try {
        $boot = ConvertTo-Hkt ((Get-CimInstance Win32_OperatingSystem).LastBootUpTime)
        if ($Ts -ge $boot -and ($Ts - $boot).TotalMinutes -lt 90) {
            $p41 = Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Kernel-Power'; Id = 41; StartTime = $boot.AddHours(-8).AddMinutes(-5).ToLocalTime() } -MaxEvents 1 -ErrorAction SilentlyContinue
            if ($p41) { return 'power-loss' }
            $wu = Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'User32'; Id = 1074; StartTime = $boot.AddHours(-8).AddHours(-1).ToLocalTime() } -MaxEvents 3 -ErrorAction SilentlyContinue |
                Where-Object { $_.Message -match 'MoUsoCoreWorker|MoNotificationUx|TrustedInstaller' }
            if ($wu) { return 'windows-update-reboot' }
            return 'reboot'
        }
    } catch { }
    try {
        $wake = Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Power-Troubleshooter'; Id = 1; StartTime = $Ts.AddMinutes(-90).AddHours(-8).ToLocalTime() } -MaxEvents 1 -ErrorAction SilentlyContinue
        if ($wake) { return 'sleep-resume' }
    } catch { }
    if (Test-Path $script:DownState) {
        try {
            $d = Get-Content $script:DownState -Raw | ConvertFrom-Json
            $since = [datetime]::Parse($d.sinceHkt)
            if ($Ts -ge $since -and ($Ts - $since).TotalHours -lt 36) { return $d.cause }
        } catch { }
    }
    return 'unknown'
}
# Scan the current IBC/launcher logs and append any new full-auth / token-login / warm-restart
# verdict to the ledger. Idempotent (id = kind + timestamp). Returns the new entries.
function Update-TouchLedger([string[]]$IbcLines, [string[]]$LauncherLines) {
    if ($null -eq $IbcLines) { $IbcLines = @(Get-Content (Get-IbcLogPath) -ErrorAction SilentlyContinue) }
    if ($null -eq $LauncherLines) { $LauncherLines = @(Get-Content $script:LauncherLog -ErrorAction SilentlyContinue) }
    $have = @{}; $ledger = Read-TouchLedger
    foreach ($e in $ledger) { $have[$e.id] = $true }
    $new = @()
    $adEv = @(); try { $adEv = @(Get-LauncherAdapterEvents $LauncherLines) } catch { }
    foreach ($ev in (Get-IbcAuthEvents $IbcLines)) {
        $id = '{0}:{1}' -f $ev.Kind, $ev.Ts.ToString('yyyyMMddTHHmmss')
        if ($have[$id]) { continue }
        $e = [ordered]@{ id = $id; kind = $ev.Kind; hkt = (Format-Hkt $ev.Ts) }
        if ($ev.Kind -eq 'full-auth') {
            $w = Get-WeeklyWindow $ev.Ts
            $prior = @($ledger + $new | Where-Object { $_.kind -eq 'full-auth' -and [datetime]::ParseExact($_.hkt.Substring(0, 19), 'yyyy-MM-dd HH:mm:ss', $null) -ge $w.GoverningBoundary })
            $e.cause = Get-FullAuthCause $ev.Ts
            # The week's ONE required touch is the first full auth after IBKR's Sunday boundary,
            # whatever triggered it. Everything after that in the same week is unplanned.
            $e.planned = ($prior.Count -eq 0)
            $e.week = $w.GoverningBoundary.ToString('yyyy-MM-dd')
            $dow = [int]$ev.Ts.DayOfWeek; $hm = $ev.Ts.Hour * 60 + $ev.Ts.Minute
            $e.rth = ($dow -ge 1 -and $dow -le 5 -and $hm -ge 22 * 60 + 30) -or ($dow -ge 2 -and $dow -le 6 -and $hm -lt 5 * 60)
            # A1: the adapter this login's token is tied to, as the gateway reported it
            try {
                $lg = @($adEv | Where-Object { $_.Kind -eq 'login' -and [math]::Abs(($_.Ts - $ev.Ts).TotalMinutes) -le 5 }) | Select-Object -Last 1
                if (-not $lg) { $lg = @($adEv | Where-Object { $_.Kind -eq 'start' -and $_.Ts -le $ev.Ts -and ($ev.Ts - $_.Ts).TotalMinutes -le 15 }) | Select-Object -Last 1 }
                if ($lg) { $e.adapter = Format-Adapter $lg.Mac }
            } catch { }
        }
        $new += [pscustomobject]$e
    }
    foreach ($v in (Get-WarmVerdicts $LauncherLines)) {
        if (-not $v.Ts) { continue }
        $id = 'warm:{0}' -f $v.Ts.ToString('yyyyMMddTHHmmss')
        if ($have[$id]) {
            # a 'accepted' verdict written early may need upgrading to rejected/transient
            continue
        }
        if ($v.Verdict -eq 'accepted' -and ((Get-HktNow) - $v.Ts).TotalMinutes -lt 3) { continue }   # too early to judge
        $w = [ordered]@{ id = $id; kind = 'warm-restart'; hkt = (Format-Hkt $v.Ts); verdict = $v.Verdict; trigger = 'daily' }
        # A restart we sent via IBC RESTART (proving restart, R1) is not the 05:45 daily one.
        $ps = Read-ProvingState
        if ($ps -and $ps.sentHkt) {
            try { if ([math]::Abs(($v.Ts - [datetime]::ParseExact($ps.sentHkt, 'yyyy-MM-dd HH:mm:ss', $null)).TotalMinutes) -lt 10) { $w.trigger = 'proving' } } catch { }
        }
        # A1: the adapter at this restart against the one the token was tied to
        try {
            $sa = @($adEv | Where-Object { $_.Kind -eq 'start' -and $_.Ts -le $v.Ts -and ($v.Ts - $_.Ts).TotalSeconds -le 120 }) | Select-Object -Last 1
            if ($sa) {
                $w.adapter = Format-Adapter $sa.Mac
                $tm = Get-TokenAdapterAt $sa.Ts $adEv
                if ($tm) { $w.loginAdapter = Format-Adapter $tm; $w.adapterMismatch = ($tm -ne $sa.Mac) }
            }
        } catch { }
        $new += [pscustomobject]$w
    }
    foreach ($e in $new) { Add-LedgerEntry $e }
    # R1: a fresh full login arms one proving restart -- only when it is switched on (A2: off by
    # default since 2026-12-17). Only on a real scan (tests inject lines).
    if (-not $PSBoundParameters.ContainsKey('IbcLines')) { try { $null = Request-ProvingRestart $new } catch { } }
    # A1: remember which adapter the current token is tied to (after the entries above, which need
    # the state as it was before). No state yet -> seed from the gateway's dated logs as well.
    if (-not $PSBoundParameters.ContainsKey('IbcLines')) {
        try { if (Read-AdapterState) { $null = Update-AdapterState $LauncherLines } else { $null = Update-AdapterState } } catch { }
    }
    return $new
}
function Test-WeekSatisfied([datetime]$Now = (Get-HktNow)) {
    $w = Get-WeeklyWindow $Now
    $hit = Read-TouchLedger | Where-Object { $_.kind -eq 'full-auth' -and
        [datetime]::ParseExact($_.hkt.Substring(0, 19), 'yyyy-MM-dd HH:mm:ss', $null) -ge $w.GoverningBoundary }
    return [bool]$hit
}

# ---------------------------------------------------------------- independence from the Claude app
# 2026-11-26 (RETRO_2FA_2026-11-24 §4b). A process started from a Claude Code shell is placed in
# that session's Windows job, next to claude.exe, and so is everything it starts. When the Claude
# desktop app quits, those processes die: Wed 25 16:41 HKT the app quit and took the watchdog and
# the LIVE gateway with it (extra YubiKey touch at 16:53). The watchdog, the login and the
# logon autostart therefore call Test-UnderClaude first. If claude.exe is in their own job or
# among their live ancestors, they re-launch through a Task Scheduler task (outside any Claude
# job) and exit. Tasks: setup-claude-independent-launchers.ps1.
if (-not ('IbkrJob' -as [type])) {
Add-Type @"
using System; using System.Runtime.InteropServices;
public class IbkrJob {
 [DllImport("kernel32.dll", SetLastError=true)] static extern bool QueryInformationJobObject(IntPtr h, int cls, IntPtr info, int len, IntPtr ret);
 // Pids in the calling process's own (innermost) job; empty when not in a job.
 public static int[] MyJobPids() { int n = 4096; IntPtr b = Marshal.AllocHGlobal(8 + n * 8);
  try { if (!QueryInformationJobObject(IntPtr.Zero, 3, b, 8 + n * 8, IntPtr.Zero)) return new int[0];
   int c = Marshal.ReadInt32(b, 4); int[] r = new int[c]; for (int i = 0; i < c; i++) r[i] = (int)Marshal.ReadInt64(b, 8 + i * 8); return r; }
  finally { Marshal.FreeHGlobal(b); } } }
"@
}
function Test-UnderClaude {
    if ($env:IBKR_TEST_UNDER_CLAUDE -in '0', '1') { return ($env:IBKR_TEST_UNDER_CLAUDE -eq '1') }
    try {
        foreach ($id in [IbkrJob]::MyJobPids()) {
            if ($id -ne $PID -and (Get-Process -Id $id -ErrorAction SilentlyContinue).ProcessName -eq 'claude') { return $true }
        }
    } catch { }
    $id = $PID
    for ($i = 0; $i -lt 15 -and $id; $i++) {
        $p = Get-CimInstance Win32_Process -Filter "ProcessId=$id" -ErrorAction SilentlyContinue
        if (-not $p) { break }
        if ($p.Name -eq 'claude.exe') { return $true }
        $id = $p.ParentProcessId
    }
    return $false
}
# Start an on-demand \IBKR\ task. Returns $true when Task Scheduler accepted it. Loop brake: a
# second hand-over of the same task within 120 s is refused (returns $false, the caller runs in
# place), so a misdetection under Task Scheduler can never become a relaunch loop.
function Start-IbkrTask([string]$TaskName) {
    $stamp = Join-Path $script:IbkrLogDir ('dispatch-{0}.txt' -f ($TaskName -replace '[^A-Za-z0-9]', '-'))
    try {
        if (Test-Path $stamp) {
            $last = [DateTime]::Parse("$(Get-Content $stamp -TotalCount 1)".Trim(), $null, 'RoundtripKind').ToUniversalTime()
            if (([DateTime]::UtcNow - $last).TotalSeconds -lt 120) { return $false }
        }
    } catch { }
    try {
        Start-ScheduledTask -TaskPath '\IBKR\' -TaskName $TaskName -ErrorAction Stop
        try { [DateTime]::UtcNow.ToString('o') | Set-Content -Path $stamp -Encoding ASCII } catch { }
        return $true
    } catch { return $false }
}

# ---------------------------------------------------------------- window finder
if (-not ('IbkrWin' -as [type])) {
Add-Type @"
using System; using System.Runtime.InteropServices; using System.Text;
public class IbkrWin { public delegate bool P(IntPtr h, IntPtr l);
 [DllImport("user32.dll")] public static extern bool EnumWindows(P p, IntPtr l);
 [DllImport("user32.dll")] public static extern int GetWindowText(IntPtr h, StringBuilder s, int n);
 [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
 public static IntPtr Find(string title){ IntPtr found=IntPtr.Zero; EnumWindows((h,l)=>{ if(IsWindowVisible(h)){var s=new StringBuilder(256); GetWindowText(h,s,256); if(s.ToString()==title){found=h; return false;}} return true;}, IntPtr.Zero); return found; } }
"@
}
