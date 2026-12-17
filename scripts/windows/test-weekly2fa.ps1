# Regression suite for IBKR_WEEKLY_2FA_SPEC (2026-11-21). Supersedes test-min2fa.ps1, whose
# trigger-time checks assumed a Windows clock in HKT and whose observe/verify chain is retired.
# Safe to run any time: never logs in, never kills IBC, never pages (push cases are offline).
#   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\windows\test-weekly2fa.ps1
# Exit code = number of failed checks.
param()
$ErrorActionPreference = 'Continue'
$repo = 'D:\quant'
$win = Join-Path $repo 'scripts\windows'
$arch = 'C:\IBC-Live\Logs\archived'
. (Join-Path $win 'ibkr-common.ps1')
. (Join-Path $win 'ib-api-handshake.ps1')
$global:IbkrNoPush = $true
$script:R = @()
function TC([string]$name, [scriptblock]$b) {
    $st = 'PASS'; $d = ''
    try { $out = & $b; if ($null -ne $out) { $d = "$out" -replace "`r?`n", ' ' } } catch { $st = 'FAIL'; $d = $_.Exception.Message }
    $script:R += [pscustomobject]@{ Name = $name; Status = $st; Detail = $d }
    Write-Host ("[{0}] {1}{2}" -f $st, $name, $(if ($d) { " -- $d" } else { '' }))
}
function Need($cond, $why) { if (-not $cond) { throw $why } }
function Lines($dir, $file) { @(Get-Content (Join-Path (Join-Path $arch $dir) $file) -ErrorAction Stop) }
function Ast($f) { $e = $null; [System.Management.Automation.Language.Parser]::ParseFile($f, [ref]$null, [ref]$e) }

# ---- 1. parse --------------------------------------------------------------------------
foreach ($f in @('watchdog.ps1', 'scripts\windows\ibkr-common.ps1', 'scripts\windows\ibkr-live-login.ps1',
        'scripts\windows\ibkr-live-autostart.ps1', 'scripts\windows\weekly-touch.ps1',
        'scripts\windows\restart-live-gateway.ps1', 'scripts\windows\ib-api-handshake.ps1',
        'scripts\windows\proving-restart.ps1', 'scripts\windows\ibkr-passkey-helper.ps1')) {
    $p = Join-Path $repo $f
    TC "parse $f" { $e = $null; [void][System.Management.Automation.Language.Parser]::ParseFile($p, [ref]$null, [ref]$e); Need ($e.Count -eq 0) (($e | ForEach-Object Message) -join '; ') }
}

# ---- 2. static invariants ----------------------------------------------------------------
TC 'config.ini: ColdRestartTime disabled (§3.3)' {
    $l = Select-String -Path 'C:\IBC-Live\config.ini' -Pattern '^ColdRestartTime=' | Select-Object -First 1
    Need ($l -and $l.Line -eq 'ColdRestartTime=') "found: $($l.Line)"
}
TC 'config.ini: AutoRestartTime outside US RTH (HKT)' {
    $l = (Select-String -Path 'C:\IBC-Live\config.ini' -Pattern '^AutoRestartTime=(.+)$').Matches[0].Groups[1].Value.Trim()
    $t = [datetime]::ParseExact($l, 'hh:mm tt', [Globalization.CultureInfo]::InvariantCulture)
    $m = $t.Hour * 60 + $t.Minute
    Need ($m -ge 5 * 60 -and $m -le 21 * 60 + 15) "AutoRestartTime=$l is inside 21:30-05:00 HKT"
    $l
}
TC 'router reboot >= 10 min away from the gateway daily restart (RETRO §3.2 H3)' {
    # Oct 23 / Oct 27: router offline 05:30:01-05:31 during the 05:30 warm restart -> 2 touches.
    # Longest router outage logged: 102 s. 10 min margin; the user chose gateway 05:45 / router 05:30.
    # Router tasks are UTC-anchored; the launcher skips any fire before 05:00 HKT.
    $l = (Select-String -Path 'C:\IBC-Live\config.ini' -Pattern '^AutoRestartTime=(.+)$').Matches[0].Groups[1].Value.Trim()
    $g = [datetime]::ParseExact($l, 'hh:mm tt', [Globalization.CultureInfo]::InvariantCulture)
    $gm = $g.Hour * 60 + $g.Minute
    $fires = @(Get-ScheduledTask -TaskName 'Xiaomi Router Restart Daily*' -ErrorAction Stop | Where-Object State -ne 'Disabled' |
        ForEach-Object { $_.Triggers } | ForEach-Object { ([datetimeoffset]::Parse($_.StartBoundary)).UtcDateTime.AddHours(8) } |
        Where-Object { $_.Hour -ge 5 } | ForEach-Object { $_.Hour * 60 + $_.Minute })
    Need ($fires.Count -ge 1) 'no router reboot fire at/after 05:00 HKT found'
    foreach ($r in $fires) {
        $d = [math]::Abs($r - $gm); $d = [math]::Min($d, 1440 - $d)
        Need ($d -ge 10) ("router reboot {0:00}:{1:00} HKT is {2} min from AutoRestartTime={3}" -f [math]::Floor($r / 60), ($r % 60), $d, $l)
    }
    "router {0} HKT vs gateway {1}" -f (($fires | ForEach-Object { '{0:00}:{1:00}' -f [math]::Floor($_ / 60), ($_ % 60) }) -join ','), $l
}
TC 'router launcher guard is HKT (dry run: 04:30 skip, 05:30 reboot)' {
    $v = 'D:\claude\xiaomi-router-reboot.vbs'
    $a = (& cscript.exe //nologo $v /dryrun /hkt:2026-11-22T04:30) -join ' '
    $b = (& cscript.exe //nologo $v /dryrun /hkt:2026-11-22T05:30) -join ' '
    Need ($a -match 'HKT SKIP pre-05:00') "04:30: $a"
    Need ($b -match 'HKT WOULD REBOOT') "05:30: $b"
}
TC 'gateway JVM pinned to HKT (vmoptions)' {
    Need ([bool](Select-String -Path "C:\Jts\ibgateway\$(Get-GatewayMajorVersion)\ibgateway.vmoptions" -Pattern '^-Duser\.timezone=Asia/Hong_Kong$')) 'missing -Duser.timezone=Asia/Hong_Kong'
}
TC 'login: every MessageBox is inside Ask(), and Ask() returns early under -Unattended' {
    $a = Ast (Join-Path $win 'ibkr-live-login.ps1')
    $shows = $a.FindAll({ param($n) $n -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and "$($n.Expression)" -match 'MessageBox' }, $true)
    foreach ($s in $shows) {
        $p = $s.Parent; while ($p -and -not ($p -is [System.Management.Automation.Language.FunctionDefinitionAst])) { $p = $p.Parent }
        Need ($p -and $p.Name -eq 'Ask') "MessageBox outside Ask() at line $($s.Extent.StartLineNumber)"
    }
    $ask = $a.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Ask' }, $true)
    Need ($ask.Body.Extent.Text -match 'if \(\$Unattended\) \{ return') 'Ask() does not short-circuit on -Unattended'
    Need (-not ($a.Extent.Text -match 'Read-Host')) 'Read-Host present'
    "$($shows.Count) MessageBox site(s), all in Ask()"
}
TC 'autostart + weekly-touch: no MessageBox / Read-Host at all' {
    foreach ($f in 'ibkr-live-autostart.ps1', 'weekly-touch.ps1') {
        $t = Get-Content (Join-Path $win $f) -Raw
        Need (-not ($t -match 'MessageBox\]::Show|Read-Host')) "$f has a modal"
    }
}
TC 'watchdog launches login hidden + -Unattended' {
    $a = Ast (Join-Path $repo 'watchdog.ps1')
    $fn = $a.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Start-LiveLogin' }, $true)
    Need ($fn.Body.Extent.Text -match '-WindowStyle Hidden') 'not hidden'
    Need ($fn.Body.Extent.Text -match "'-Unattended'") 'no -Unattended'
}
TC 'no local-clock log stamps in the gateway scripts' {
    $bad = @()
    foreach ($f in 'watchdog.ps1', 'scripts\windows\ibkr-live-login.ps1', 'scripts\windows\ibkr-live-autostart.ps1',
            'scripts\windows\weekly-touch.ps1', 'scripts\windows\restart-live-gateway.ps1') {
        $t = Get-Content (Join-Path $repo $f) -Raw
        if ($t -match "Get-Date -Format 'yyyy|-f \(Get-Date\)|\(Get-Date\)\.Hour") { $bad += $f }
    }
    Need ($bad.Count -eq 0) ($bad -join ', ')
}

# ---- 3. Docker live gateway parked (§3.2) --------------------------------------------------
TC 'docker live gateway: restart=no, not running, hold file' {
    $o = (& wsl.exe -e bash -lc "docker inspect -f '{{.State.Status}} {{.HostConfig.RestartPolicy.Name}}' quant-ibgateway-live-docker 2>/dev/null || echo absent; test -f /home/cap/.container-hold/quant-ibgateway-live-docker && echo held") -join ' '
    Need ($o -match 'absent' -or ($o -match '^(exited|created) no' -and $o -match 'held')) $o
    $o
}
TC 'compose: live docker gateway has no LIVE credentials + restart no' {
    $t = Get-Content (Join-Path $repo 'docker-compose.live.yml') -Raw
    $blk = [regex]::Match($t, '(?ms)^  ib-gateway-live:.*?(?=^  \S|\z)').Value
    Need ($blk -match 'restart: "no"') 'restart is not "no"'
    Need (-not ($blk -match '(?m)^\s+- \.env\.live')) '.env.live still wired in'
}

# ---- 4. tasks ---------------------------------------------------------------------------
TC 'retired tasks disabled (Restart Observe / Restart Verify)' {
    foreach ($n in 'Restart Observe', 'Restart Verify') {
        $t = Get-ScheduledTask -TaskPath '\IBKR\' -TaskName $n -ErrorAction SilentlyContinue
        Need (-not $t -or $t.State -eq 'Disabled') "$n is $($t.State)"
    }
}
TC 'no failing enabled \IBKR\ task (watchdog would page)' {
    . { function Write-Log { } }
    $a = Ast (Join-Path $repo 'watchdog.ps1')
    $fn = $a.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Test-IbkrTasks' }, $true)
    Invoke-Expression $fn.Extent.Text
    $bad = @(Test-IbkrTasks); Need ($bad.Count -eq 0) ($bad -join ', ')
}

# ---- 5. classifier + ledger fixtures (archived real logs) ----------------------------------
$fx = @(
    @{ d = '20261103_203157_login'; age = 100; want = 'token-rejected' },   # Nov 3 20:30 token refused
    @{ d = '20261120_043159_login'; age = 100; want = 'token-rejected' },   # Nov 20 20:30 token refused
    @{ d = '20261024_053205_login'; age = 120; want = 'starting' },         # Oct 24 05:30 restart, completed 05:32:38
    @{ d = '20261120_233113_login'; age = 600; want = 'logged-out' }        # today: 2FA closed, logged out
)
foreach ($f in $fx) {
    TC "Get-IbcState $($f.d) -> $($f.want)" {
        $s = Get-IbcState -IbcLines (Lines $f.d 'IBC-3.24.0_GATEWAY-1047_.txt') -LauncherLines (Lines $f.d 'launcher.log') -JavaAgeSec $f.age -PromptOpen 0 -ProcCount 1
        Need ($s -eq $f.want) "got $s"
    }
}
TC 'Get-IbcState: no process -> none; open prompt -> prompt-pending' {
    Need ((Get-IbcState -IbcLines @() -LauncherLines @() -ProcCount 0) -eq 'none') 'none'
    Need ((Get-IbcState -IbcLines @() -LauncherLines @() -ProcCount 1 -PromptOpen 1) -eq 'prompt-pending') 'pending'
}
TC 'auth events: Nov 19 full auth then Nov 20 token restart (no login)' {
    $ev = @(Get-IbcAuthEvents (Lines '20261120_043159_login' 'IBC-3.24.0_GATEWAY-1047_.txt'))
    $full = @($ev | Where-Object Kind -eq 'full-auth')
    Need ($full.Count -eq 1 -and $full[0].Ts -eq [datetime]'2026-11-19 21:48:24') ("got " + (($ev | ForEach-Object { "$($_.Kind)@$($_.Ts)" }) -join ','))
}
TC 'auth events: Nov 9 full auth + 20:30 token login' {
    $ev = @(Get-IbcAuthEvents (Lines '20261110_042907_login' 'IBC-3.24.0_GATEWAY-1047_.txt'))
    $k = ($ev | ForEach-Object Kind) -join ','
    Need ($k -eq 'full-auth,token-login') "got $k"
}
TC 'warm verdicts: Nov 3 rejected, Nov 9 accepted' {
    $a = @(Get-WarmVerdicts (Lines '20261103_203157_login' 'launcher.log'))
    $b = @(Get-WarmVerdicts (Lines '20261110_042907_login' 'launcher.log'))
    Need ($a.Count -ge 1 -and $a[-1].Verdict -eq 'rejected') "Nov3: $(($a | ForEach-Object Verdict) -join ',')"
    Need ($b.Count -ge 1 -and $b[-1].Verdict -eq 'accepted') "Nov9: $(($b | ForEach-Object Verdict) -join ',')"
}
TC 'ledger: first full auth after the Sunday boundary is planned, the next one is not; idempotent' {
    $tmp = New-Item -ItemType Directory -Force -Path (Join-Path $env:TEMP "w2fa_$PID")
    $saved = $script:LedgerFile, $script:WeeklyState, $script:DownState
    $script:LedgerFile = Join-Path $tmp 'l.jsonl'; $script:WeeklyState = Join-Path $tmp 's.json'; $script:DownState = Join-Path $tmp 'd.json'
    try {
        $lines = @('2026-11-15 22:03:56:458 IBC: Second Factor Authentication initiated', '2026-11-15 22:04:19:044 IBC: Login has completed',
                   '2026-11-15 20:30:11:158 IBC: Starting Gateway',
                   '2026-11-16 12:32:22:918 IBC: Second Factor Authentication initiated', '2026-11-16 12:33:18:663 IBC: Login has completed')
        $n1 = @(Update-TouchLedger -IbcLines $lines -LauncherLines @())
        $n2 = @(Update-TouchLedger -IbcLines $lines -LauncherLines @())
        Need ($n1.Count -eq 2) "first scan added $($n1.Count)"
        Need ($n2.Count -eq 0) "second scan added $($n2.Count) (not idempotent)"
        Need ($n1[0].planned -eq $true -and $n1[1].planned -eq $false) "planned flags: $($n1[0].planned),$($n1[1].planned)"
        Need ($n1[0].week -eq '2026-11-15') "week=$($n1[0].week)"
    } finally { $script:LedgerFile, $script:WeeklyState, $script:DownState = $saved; Remove-Item $tmp -Recurse -Force }
}

# ---- 6. weekly window (injected HKT clock) ---------------------------------------------------
$empty = [pscustomobject]@{ reminderWeek = ''; touchWeek = ''; touchLaunchedAt = ''; reportWeek = '' }
$cases = @(
    @{ t = '2026-11-21 05:59'; hold = $false; due = '' },
    @{ t = '2026-11-21 06:00'; hold = $true;  due = '' },
    @{ t = '2026-11-21 16:45'; hold = $true;  due = '' },
    @{ t = '2026-11-22 20:26'; hold = $true;  due = 'reminder' },
    @{ t = '2026-11-22 20:36'; hold = $false; due = 'touch' },
    @{ t = '2026-11-22 23:40'; hold = $false; due = '' },
    @{ t = '2026-11-23 09:05'; hold = $false; due = 'report' },
    @{ t = '2026-11-20 12:00'; hold = $false; due = '' }
)
foreach ($c in $cases) {
    TC "weekly window @ $($c.t) HKT: hold=$($c.hold) due='$($c.due)'" {
        $now = [datetime]$c.t
        $w = Get-WeeklyWindow $now
        $d = Get-DueWeeklyPhase $now $empty
        Need ($w.InHold -eq $c.hold) "hold=$($w.InHold)"
        Need ($d -eq $c.due) "due='$d'"
    }
}
TC 'weekly window: done phases are not re-dispatched' {
    $done = [pscustomobject]@{ reminderWeek = '2026-11-22'; touchWeek = '2026-11-22'; touchLaunchedAt = ''; reportWeek = '2026-11-23' }
    foreach ($t in '2026-11-22 20:26', '2026-11-22 20:36', '2026-11-23 09:05') { $d = Get-DueWeeklyPhase ([datetime]$t) $done; Need ($d -eq '') "$t -> '$d'" }
}
TC 'clock is HKT from UTC, independent of the Windows timezone' {
    $global:IbkrNowOverride = $null
    $diff = [math]::Abs(((Get-HktNow) - [DateTime]::UtcNow.AddHours(8)).TotalSeconds)
    Need ($diff -lt 2) "Get-HktNow off by ${diff}s"
    "Windows TZ=$((Get-TimeZone).Id); HKT now=$(Format-Hkt (Get-HktNow))"
}

# ---- 7. throttle + lock -------------------------------------------------------------------
TC 'launch budget: 3 launches in 30 min -> refused' {
    $saved = $script:LaunchFile; $script:LaunchFile = Join-Path $env:TEMP "w2fa_launch_$PID.txt"
    try {
        Need (Test-LaunchBudget) 'empty budget refused'
        1..3 | ForEach-Object { Register-IbcLaunch 'test' }
        Need (-not (Test-LaunchBudget)) '4th launch allowed'
    } finally { Remove-Item $script:LaunchFile -Force -ErrorAction SilentlyContinue; $script:LaunchFile = $saved }
}
TC 'login lock is exclusive across processes' {
    $m = Enter-LoginLock
    Need $m 'could not take the lock (a login run is active?)'
    try {
        $other = & powershell.exe -NoProfile -Command ". 'D:\quant\scripts\windows\ibkr-common.ps1'; if (Enter-LoginLock) { 'GOT' } else { 'REFUSED' }"
        Need ("$other" -match 'REFUSED') "second process: $other"
    } finally { $m.ReleaseMutex(); $m.Dispose() }
}

# ---- 8. push matrix (offline) + weekly-touch dry run ---------------------------------------------
TC 'gateway-push matrix incl. gateway cap exemption (offline)' {
    $out = (& wsl.exe -e bash /mnt/d/quant/scripts/gateway_push_test.sh) -join "`n"
    Need ($LASTEXITCODE -eq 0) (($out -split "`n" | Where-Object { $_ -match '^FAIL' }) -join ' | ')
    ([regex]::Matches($out, '(?m)^PASS ')).Count.ToString() + ' cases'
}
TC 'weekly-touch -DryRun decides and changes nothing' {
    $before = if (Test-Path $script:WeeklyState) { Get-Content $script:WeeklyState -Raw } else { '' }
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $win 'weekly-touch.ps1') -Phase touch -DryRun | Out-Null
    Need ($LASTEXITCODE -eq 0) "exit $LASTEXITCODE"
    $after = if (Test-Path $script:WeeklyState) { Get-Content $script:WeeklyState -Raw } else { '' }
    Need ($before -eq $after) 'state file changed'
    $last = Get-Content 'C:\IBC-Live\Logs\weekly-touch.log' -Tail 1
    Need ($last -match 'decision=(login|cold|skip|nokey-wait|nokey-keep) .*keyPresent=') "log: $last"
    $last
}
TC 'weekly-touch -DryRun with the key absent: no login launched (F2)' {
    $env:IBKR_TEST_KEY = '0'
    try {
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $win 'weekly-touch.ps1') -Phase touch -DryRun | Out-Null
        $last = Get-Content 'C:\IBC-Live\Logs\weekly-touch.log' -Tail 1
        Need ($last -match 'decision=(nokey-wait|nokey-keep|skip) .*keyPresent=False') "log: $last"
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $win 'weekly-touch.ps1') -Phase reminder -DryRun | Out-Null
        $rem = Get-Content 'C:\IBC-Live\Logs\weekly-touch.log' -Tail 1
        Need ($rem -match 'keyPresent=False\): .*NOT PLUGGED IN') "reminder: $rem"
    } finally { Remove-Item Env:\IBKR_TEST_KEY -ErrorAction SilentlyContinue }
    ($last -replace '^.*decision=', 'decision=')
}

# ---- 8b. gateway-down policy: key wait, one page per incident, quiet window (RETRO_2FA_2026-11-24 F2-F4)
$cfg = Get-WeeklyConfig
function Act($now, $key, $wait, $paged, $due, $busy) {
    Get-GatewayDownAction ([datetime]$now) $key $wait $(if ($paged) { [datetime]$paged } else { $null }) $due $busy $cfg
}
TC 'F4 quiet window is 05:00-08:00 HKT, outside US RTH 22:30-05:00' {
    Need ($cfg.quietStart -eq '05:00' -and $cfg.quietEnd -eq '08:00') "config $($cfg.quietStart)-$($cfg.quietEnd)"
    foreach ($c in @(@('2026-11-24 04:59', $false), @('2026-11-24 05:00', $true), @('2026-11-24 05:47', $true),
                     @('2026-11-24 07:59', $true), @('2026-11-24 08:00', $false), @('2026-11-24 22:30', $false))) {
        Need ((Test-QuietWindow ([datetime]$c[0]) $cfg) -eq $c[1]) "$($c[0]) -> expected $($c[1])"
    }
}
TC 'F3 re-page checkpoints: crossed only between pages' {
    $cases = @(
        @('2026-11-24 05:47', '2026-11-24 07:59', $false), @('2026-11-24 05:47', '2026-11-24 08:00', $true),
        @('2026-11-24 08:00', '2026-11-24 11:59', $false), @('2026-11-24 08:00', '2026-11-24 12:00', $true),
        @('2026-11-24 18:00', '2026-11-24 21:29', $false), @('2026-11-24 18:00', '2026-11-24 21:30', $true),
        @('2026-11-23 21:31', '2026-11-24 07:00', $false), @('2026-11-23 21:31', '2026-11-24 08:05', $true))
    foreach ($c in $cases) { Need ((Test-RepageDue ([datetime]$c[0]) ([datetime]$c[1]) $cfg) -eq $c[2]) "$($c[0]) -> $($c[1]) expected $($c[2])" }
}
TC 'F4 replay Tue Nov 24: rejected 05:45 token -> no prompt/page until 08:00, then one of each' {
    # The user was asleep (nobody at the PC). RETRO_RELOGIN_2026-12-04 S1: presence makes no
    # difference in the quiet window either (8e), so both are checked.
    $a = Get-GatewayDownAction ([datetime]'2026-11-24 05:47') $true $false $null $true $false $cfg $false
    Need (-not $a.Launch -and -not $a.Page -and $a.Quiet) "05:47 launch=$($a.Launch) page=$($a.Page)"
    $a = Get-GatewayDownAction ([datetime]'2026-11-24 05:47') $true $false $null $true $false $cfg $true
    Need (-not $a.Launch -and -not $a.Page) "05:47 'present' launch=$($a.Launch) page=$($a.Page)"
    $a = Get-GatewayDownAction ([datetime]'2026-11-24 07:59') $true $false $null $true $false $cfg $false
    Need (-not $a.Launch -and -not $a.Page) '07:59 acted'
    $a = Act '2026-11-24 08:00' $true $false $null $false $false
    Need ($a.Launch -and $a.Page -and $a.Kind -eq 'down') "08:00 launch=$($a.Launch) page=$($a.Page) kind=$($a.Kind)"
}
TC 'F3 replay: re-prompts after the first page do not page; checkpoint re-pages once' {
    $p = '2026-11-24 08:00'
    foreach ($t in '2026-11-24 08:05', '2026-11-24 09:00', '2026-11-24 10:57', '2026-11-24 11:59') {
        $a = Act $t $true $false $p $true $false
        Need ($a.Launch -and -not $a.Page) "$t launch=$($a.Launch) page=$($a.Page)"
    }
    $a = Act '2026-11-24 12:00' $true $false $p $false $false
    Need ($a.Page -and $a.Kind -eq 'checkpoint' -and $a.Launch) "12:00 page=$($a.Page) kind=$($a.Kind)"
    $a = Act '2026-11-24 12:20' $true $false $p $true $true
    Need (-not $a.Launch) 'launched while a login run is busy'
}
TC 'F2 replay Sun Nov 22 20:35: key absent -> one page, no launches, launch on insert' {
    $a = Act '2026-11-22 21:35' $false $false $null $true $false
    Need ($a.Page -and $a.Kind -eq 'nokey' -and -not $a.Launch -and $a.KeyWait) "first: page=$($a.Page) launch=$($a.Launch)"
    $pages = 0; $launches = 0; $t = [datetime]'2026-11-22 21:35:20'
    while ($t -lt [datetime]'2026-11-23 21:19') {
        $a = Act $t $false $true '2026-11-22 21:35' $true $false
        if ($a.Page) { $pages++ }; if ($a.Launch) { $launches++ }
        $t = $t.AddMinutes(10)
    }
    Need ($launches -eq 0) "$launches launches while the key was absent (Nov 22-23: 24)"
    # checkpoints crossed in 23.7 h: 08:00, 12:00, 18:00 (each re-pages once per crossing in the
    # real loop because PagedAt advances; here PagedAt is pinned, so count crossings separately)
    $cross = 0; $last = [datetime]'2026-11-22 21:35'; $t = $last.AddMinutes(10)
    while ($t -lt [datetime]'2026-11-23 21:19') {
        $a = Act $t $false $true $last $true $false
        if ($a.Page) { $cross++; $last = $t }
        $t = $t.AddMinutes(10)
    }
    Need ($cross -eq 3) "$cross re-pages over the night/day (expected 3: 08:00 12:00 18:00; Nov 22-23: ~40)"
    $a = Act '2026-11-23 21:19' $true $true '2026-11-23 18:00' $false $false
    Need ($a.Launch -and -not $a.Page -and -not $a.KeyWait -and $a.Ack -and $a.Kind -eq 'key-inserted') "insert: launch=$($a.Launch) page=$($a.Page)"
    $a = Act '2026-11-24 06:10' $true $true $null $false $false
    Need ($a.Launch -and -not $a.Page) 'key inserted inside the quiet window must still launch (human present)'
    $a = Act '2026-11-24 06:10' $false $false $null $true $false
    Need (-not $a.Page -and -not $a.Launch -and $a.KeyWait) 'key absent in the quiet window must not page'
    "1 page + $cross checkpoint re-pages, 0 launches, launch on insert"
}
TC 'F2 login script: key absent pages nobody' {
    $src = Get-Content (Join-Path $win 'ibkr-live-login.ps1') -Raw
    $line = ($src -split "`n" | Where-Object { $_ -match "Done 1 'YubiKey not plugged in" }) -join ''
    Need ($line -and $line -notmatch '-Page') "key-absent Done still pages: $line"
    $b = ($src -split "`n" | Where-Object { $_ -match 'launch budget exhausted' }) -join ''
    Need ($b -match "-Page:\(\`$Reason -ne 'watchdog'\)") "budget page not gated: $b"
}
TC 'F2-F4 wired into the watchdog loop' {
    $src = Get-Content (Join-Path $repo 'watchdog.ps1') -Raw
    Need ($src -match 'Get-GatewayDownAction') 'watchdog does not call Get-GatewayDownAction'
    Need ($src -match 'Test-YubiKeyPresent') 'watchdog does not poll the key'
    Need ($src -notmatch 're-launching the passkey login\$tag') 'old per-re-prompt page still present'
}

# ---- 8d. IBKR_2FA_FLOOR_SPEC (2026-12-03): P1-a presence, R1 proving restart, R2 tidy stop ------
function ActP($now, $key, $wait, $paged, $due, $busy, $present) {
    Get-GatewayDownAction ([datetime]$now) $key $wait $(if ($paged) { [datetime]$paged } else { $null }) $due $busy $cfg $present
}
TC 'P1-a nobody at the PC: page, but no prompt' {
    $a = ActP '2026-12-02 08:00' $true $false $null $true $false $false
    Need ($a.Page -and $a.Kind -eq 'down' -and -not $a.Launch) "page=$($a.Page) launch=$($a.Launch)"
    $a = ActP '2026-12-02 08:00' $true $false $null $true $false $true
    Need ($a.Page -and $a.Launch) "present: page=$($a.Page) launch=$($a.Launch)"
}
TC 'P1-a replay Wed Dec 2: empty desk 08:00-20:30 -> 0 prompts (was 13), 3 checkpoint pages; prompt at 20:33 when back' {
    $launch = 0; $pages = 0; $last = $null; $t = [datetime]'2026-12-02 08:00'
    while ($t -lt [datetime]'2026-12-02 20:33') {
        $a = ActP $t $true $false $last $true $false $false
        if ($a.Launch) { $launch++ }; if ($a.Page) { $pages++; $last = $t }
        $t = $t.AddMinutes(5)
    }
    Need ($launch -eq 0) "$launch prompts to an empty desk"
    Need ($pages -eq 3) "$pages pages (expected 3: first page 08:00, checkpoints 12:00 and 18:00)"
    $a = ActP '2026-12-02 20:33' $true $false $last $true $false $true
    Need ($a.Launch -and -not $a.Page) "back at the PC: launch=$($a.Launch) page=$($a.Page)"
    "0 prompts, $pages pages, prompt on return"
}
TC 'S1 quiet window: present or absent -> nothing (the Dec 3 exception is reverted)' {
    $a = ActP '2026-12-02 06:30' $true $false $null $true $false $true
    Need (-not $a.Launch -and -not $a.Page) "present: launch=$($a.Launch) page=$($a.Page)"
    $a = ActP '2026-12-02 06:30' $true $false $null $true $false $false
    Need (-not $a.Launch -and -not $a.Page) "absent: launch=$($a.Launch) page=$($a.Page)"
}
TC 'P1-a key-absent / key-inserted rules unchanged by presence' {
    $a = ActP '2026-12-02 12:00' $false $false $null $true $false $false
    Need ($a.Page -and $a.Kind -eq 'nokey' -and -not $a.Launch) 'key absent'
    $a = ActP '2026-12-02 12:10' $true $true '2026-12-02 12:00' $false $false $false
    Need ($a.Launch -and $a.Kind -eq 'key-inserted') 'insert is presence by definition'
}
TC 'P1-a presence probe works in this session' {
    $global:IbkrIdleOverride = $null
    $s = Get-IdleSeconds
    Need ($s -ge 0) "GetLastInputInfo returned $s"
    $global:IbkrLockedOverride = $false
    $global:IbkrIdleOverride = 30; Need (Test-UserPresent 120) 'override 30s not present'
    $global:IbkrIdleOverride = 900; Need (-not (Test-UserPresent 120)) 'override 900s present'
    $global:IbkrIdleOverride = $null; $global:IbkrLockedOverride = $null
    "idle now {0:N0}s" -f $s
}
TC 'P1-a wired into the watchdog' {
    $src = Get-Content (Join-Path $repo 'watchdog.ps1') -Raw
    Need ($src -match 'Test-UserPresent') 'watchdog does not check presence'
    Need ($src -match '\(Get-WeeklyConfig\) \$present') 'presence not passed to Get-GatewayDownAction'
    Need ($src -match 'when you are at the PC, unlock it') 'page text does not tell an absent user what to do'
}
# ---- 8e. RETRO_RELOGIN_2026-12-04: S1 quiet window, S2 explicit presence, S3 gap, S4 HKT helper log
function ActS($now, $paged, $due, $present, $await, $gap, $key = $true, $wait = $false, $busy = $false) {
    Get-GatewayDownAction ([datetime]$now) $key $wait $(if ($paged) { [datetime]$paged } else { $null }) $due $busy $cfg $present $await $gap
}
TC 'S2 a locked session is never present, whatever the idle time says' {
    $global:IbkrIdleOverride = 0
    $global:IbkrLockedOverride = $true;  Need (-not (Test-UserPresent 120)) 'locked + idle 0 counted as present'
    $global:IbkrLockedOverride = $false; Need (Test-UserPresent 120) 'unlocked + idle 0 not present'
    $global:IbkrIdleOverride = $null; $global:IbkrLockedOverride = $null
    "locked now: $(Test-SessionLocked)"
}
TC 'S2 await-replug rule: 2 auto-prompts, or 1 whose dialog never appeared' {
    Need (-not (Test-AwaitReplug 0 $true)) '0 prompts'
    Need (-not (Test-AwaitReplug 1 $false)) '1 prompt, dialog appeared'
    Need (Test-AwaitReplug 1 $true) '1 prompt, no dialog'
    Need (Test-AwaitReplug 2 $false) '2 prompts'
}
TC 'S2 awaiting a replug: no prompt even when present and due; checkpoint pages ask for the replug; insert launches' {
    $a = ActS '2026-12-04 09:30' '2026-12-04 08:02' $true $true $true $true
    Need (-not $a.Launch -and -not $a.Page) "09:30 launch=$($a.Launch) page=$($a.Page)"
    $a = ActS '2026-12-04 12:00' '2026-12-04 08:02' $true $true $true $true
    Need ($a.Page -and $a.Kind -eq 'replug' -and -not $a.Launch) "12:00 page=$($a.Page) kind=$($a.Kind) launch=$($a.Launch)"
    $a = ActS '2026-12-04 12:10' '2026-12-04 12:00' $false $false $true $false $true $true
    Need ($a.Launch -and $a.Kind -eq 'key-inserted') "replug: launch=$($a.Launch) kind=$($a.Kind)"
    $a = ActS '2026-12-04 06:10' $null $false $false $true $false $true $true
    Need ($a.Launch -and $a.Kind -eq 'key-inserted') 'a replug in the quiet window must launch'
}
TC 'S3 under 30 min since the last auto-prompt: no launch, even on a checkpoint page' {
    $a = ActS '2026-12-04 12:00' '2026-12-04 09:00' $false $true $false $false
    Need ($a.Page -and $a.Kind -eq 'checkpoint' -and -not $a.Launch) "page=$($a.Page) launch=$($a.Launch)"
    $a = ActS '2026-12-04 12:00' '2026-12-04 09:00' $false $true $false $true
    Need ($a.Page -and $a.Launch) 'gap ok: checkpoint should launch'
}
TC 'S2 helper "no Security dialog" lines: HKT-stamped and after the first prompt only' {
    $l = @('2026-12-04 08:00:30 HKT === helper started (elevated=True)',
           '2026-12-04 08:01:31 HKT no Security dialog for this attempt within 60s -- nothing done')
    Need (Test-HelperNoDialogSince ([datetime]'2026-12-04 08:00') $l) 'missed a fresh no-dialog line'
    Need (-not (Test-HelperNoDialogSince ([datetime]'2026-12-04 08:05') $l)) 'counted a line before the prompt'
    $est = @('2026-12-03 19:01:31 no Security dialog for this attempt within 60s -- nothing done')
    Need (-not (Test-HelperNoDialogSince ([datetime]'2026-12-03 08:00') $est)) 'counted an old EST-stamped line'
}
TC 'S1-S3 replay Thu Dec 4: idle 0 all morning, 05:45 rejection -> 1 prompt + 2 pages (was 25 launch decisions), touch after a replug' {
    # Mirrors the watchdog loop state: 20 s cycles, 30-min gap, await-replug after a no-dialog prompt.
    $t = [datetime]'2026-12-04 05:46:40'; $paged = $null; $cool = 0; $auto = 0; $first = $null; $await = $false
    $launch = 0; $pages = 0; $kinds = @(); $helper = @()
    while ($t -lt [datetime]'2026-12-04 08:56') {
        if ($cool -gt 0) { $cool-- }
        if (-not $await -and $auto -gt 0 -and (Test-AwaitReplug $auto (Test-HelperNoDialogSince $first $helper))) {
            $await = $true; $pages++; $kinds += 'replug-now'; $paged = $t
        }
        $a = ActS $t $paged ($cool -le 0) $true $await ($cool -le 0)
        if ($a.Ack) { $paged = $t }
        if ($a.Page) { $pages++; $kinds += $a.Kind; $paged = $t }
        if ($a.Launch) {
            $launch++; $cool = 90; $auto++; if ($null -eq $first) { $first = $t }
            # the locked screen: the helper finds no dialog a minute later
            $helper += ('{0} HKT no Security dialog for this attempt within 60s -- nothing done' -f $t.AddSeconds(61).ToString('yyyy-MM-dd HH:mm:ss'))
        }
        $t = $t.AddSeconds(20)
    }
    Need ($launch -eq 1) "$launch auto-prompts (expected 1, at 08:00)"
    Need ($pages -eq 2) "$pages pages ($($kinds -join ',')) expected 2: down 08:00 + replug"
    $a = ActS '2026-12-04 08:56' $paged $false $true $true $false $true $true
    Need ($a.Launch -and $a.Kind -eq 'key-inserted') 'replug at 08:56 did not launch'
    "1 prompt, pages: $($kinds -join ', '), replug launches"
}
TC 'S2 YubiKey arrival stamp readable (replug detection)' {
    if (-not (Test-YubiKeyPresent)) { return 'key not plugged in -- skipped' }
    $global:IbkrKeyArrivalOverride = $null
    $a = Get-YubiKeyArrival
    Need ($a -match '\|\d{4}-') "arrival stamp unreadable: '$a'"
    $a
}
TC 'S1-S4 wired' {
    $src = Get-Content (Join-Path $repo 'watchdog.ps1') -Raw
    Need ($src -match 'Get-YubiKeyArrival') 'watchdog does not watch for a replug'
    Need ($src -match 'Test-AwaitReplug') 'watchdog has no await-replug state'
    Need ($src -match '\$promptGapCycles = 90') 'no 30-min prompt gap'
    Need ($src -match '\$gwAwaitReplug \$gapOk') 'await/gap not passed to Get-GatewayDownAction'
    $c = Get-Content (Join-Path $win 'ibkr-common.ps1') -Raw
    Need ($c -notmatch 'someone is at the PC -- launching') 'S1: quiet-window present exception still there'
    $h = Get-Content (Join-Path $win 'ibkr-passkey-helper.ps1') -Raw
    Need ($h -match 'HH:mm:ss\} HKT \{1\}.*UtcNow\.AddHours\(8\)') 'S4: helper log not HKT'
}
$armed = [pscustomobject]@{ authHkt = '2026-12-01 21:49:25'; authCause = 'power-loss'; dueHkt = '2026-12-01 21:59:25'; status = 'due'; note = ''; sentHkt = ''; verdict = '' }
function PD($now, $logged = $true, $present = $true, $busy = $false, $runs = 0, $hold = $false, $st = $armed) {
    Get-ProvingDecision ([datetime]$now) $st $logged $present $busy $runs 345 $hold
}
TC 'R1 decision: Tue Dec 1 21:49 login (cause power-loss) -> runs 22:00 HKT (08:00 New York, before the open)' {
    Need ((PD '2026-12-01 21:55').Action -eq 'wait') 'before due'
    Need ((PD '2026-12-01 22:00').Action -eq 'run') 'pre-open should run'
    Need ((PD '2026-12-01 22:00' -present $false).Action -eq 'wait') 'absent should wait'
    Need ((PD '2026-12-01 22:35' -present $false).Action -eq 'wait') 'RTH (22:35 HKT = 09:35 ET) should wait'
    Need ((PD '2026-12-02 00:00').Action -eq 'skip') 'should expire after 2 h'
}
TC 'R1 US market hours are New York time, DST-aware' {
    foreach ($c in @(@('2026-12-01 22:29', $true), @('2026-12-01 22:20', $false), @('2026-12-02 04:59', $true), @('2026-12-02 05:10', $false),
                     @('2026-07-01 21:35', $true), @('2026-07-01 21:20', $false), @('2026-12-05 23:00', $false), @('2026-12-08 01:00', $true))) {
        Need ((Test-UsRth ([datetime]$c[0])) -eq $c[1]) "$($c[0]) HKT -> expected $($c[1])"
    }
}
$sun = [pscustomobject]@{ authHkt = '2026-11-29 20:36:46'; authCause = 'weekly-touch'; dueHkt = '2026-11-29 20:46:46'; status = 'due'; note = ''; sentHkt = ''; verdict = '' }
TC 'R1 decision: Sunday 20:36 weekly touch -> runs at 20:47 when present' {
    Need ((PD '2026-11-29 20:47' -st $sun).Action -eq 'run') 'present+logged in should run'
    Need ((PD '2026-11-29 20:47' -present $false -st $sun).Action -eq 'wait') 'absent should wait'
    Need ((PD '2026-11-29 20:47' -logged $false -st $sun).Action -eq 'wait') 'not logged in should wait'
    Need ((PD '2026-11-29 20:47' -busy $true -st $sun).Action -eq 'wait') 'busy should wait'
    Need ((PD '2026-11-29 20:47' -runs 2 -st $sun).Action -eq 'skip') 'cap 2/24h should skip'
    Need ((PD '2026-11-29 20:47' -hold $true -st $sun).Action -eq 'skip') 'weekend hold should skip'
}
TC 'R1 decision: within 60 min of the 05:45 daily restart -> skip; disarmed -> none' {
    $early = [pscustomobject]@{ authHkt = '2026-12-02 04:40:00'; authCause = 'x'; dueHkt = '2026-12-02 05:00:00'; status = 'due'; note = ''; sentHkt = ''; verdict = '' }
    $d = PD '2026-12-02 05:10' -st $early
    Need ($d.Action -eq 'skip' -and $d.Note -match 'daily restart') "$($d.Action): $($d.Note)"
    $done = [pscustomobject]@{ authHkt = '2026-11-29 20:36:46'; authCause = 'x'; dueHkt = '2026-11-29 20:46:46'; status = 'done'; note = ''; sentHkt = ''; verdict = 'accepted' }
    Need ((PD '2026-11-29 20:50' -st $done).Action -eq 'none') 'done state must not run again'
}
TC 'R1 arming (switched on): fresh full auth arms (due +10 min); stale or token-login does not' {
    $on = @{ provingRestart = $true }
    $saved = $script:ProvingState; $script:ProvingState = Join-Path $env:TEMP "w2fa_prove_$PID.json"
    try {
        $fa = [pscustomobject]@{ kind = 'full-auth'; hkt = '2026-12-03 21:50:13 HKT'; cause = 'unknown' }
        $s = Request-ProvingRestart @($fa) ([datetime]'2026-12-03 21:52') -Cfg $on
        Need ($s -and $s.status -eq 'due' -and $s.dueHkt -eq '2026-12-03 22:00:13') "armed: $($s | ConvertTo-Json -Compress)"
        Need (Test-ProvingDue ([datetime]'2026-12-03 22:01') (Read-ProvingState)) 'not due at 22:01'
        Need (-not (Test-ProvingDue ([datetime]'2026-12-03 21:59') (Read-ProvingState))) 'due too early'
        Remove-Item $script:ProvingState -Force
        Need ($null -eq (Request-ProvingRestart @($fa) ([datetime]'2026-12-04 05:00') -Cfg $on)) 'stale (>6h) auth armed'
        Need ($null -eq (Request-ProvingRestart @([pscustomobject]@{ kind = 'token-login'; hkt = '2026-12-03 21:50:13 HKT' }) ([datetime]'2026-12-03 21:52') -Cfg $on)) 'token-login armed'
    } finally { Remove-Item $script:ProvingState -Force -ErrorAction SilentlyContinue; $script:ProvingState = $saved }
}
TC 'R1 ledger: injected-line scans never arm a proving restart' {
    $src = Get-Content (Join-Path $win 'ibkr-common.ps1') -Raw
    Need ($src -match "ContainsKey\('IbcLines'\)\) \{ try \{ \`$null = Request-ProvingRestart") 'guard missing'
}
TC 'R1/R2 Send-IbcCommand: OK reply parsed; closed port -> refused' {
    $port = Get-Random -Minimum 41000 -Maximum 49000
    $job = Start-Job -ArgumentList $port -ScriptBlock {
        param($p)
        $l = [System.Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, $p); $l.Start()
        $c = $l.AcceptTcpClient(); $s = $c.GetStream(); $r = New-Object IO.StreamReader($s); $w = New-Object IO.StreamWriter($s)
        $cmd = $r.ReadLine(); $w.WriteLine("OK got $cmd"); $w.Flush(); Start-Sleep -Milliseconds 500; $c.Close(); $l.Stop(); $cmd
    }
    try {
        $ok = $null
        for ($i = 0; $i -lt 40 -and -not $ok; $i++) {
            Start-Sleep -Milliseconds 250
            $t = Send-IbcCommand 'RESTART' 5 $port
            if ($t.Reply -ne 'refused') { $ok = $t }
        }
        Need ($ok -and $ok.Ok -and $ok.Reply -match 'OK got RESTART') "reply: $($ok.Reply)"
    } finally { $job | Wait-Job -Timeout 10 | Out-Null; Remove-Job $job -Force }
    $n = Send-IbcCommand 'STOP' 3 65531
    Need ($n.Reply -eq 'refused' -and -not $n.Ok) "closed port: $($n.Reply)"
}
TC 'R1 config.ini: IBC command server on, loopback only' {
    $p = (Select-String -Path 'C:\IBC-Live\config.ini' -Pattern '^CommandServerPort=(\d+)').Matches[0].Groups[1].Value
    $b = (Select-String -Path 'C:\IBC-Live\config.ini' -Pattern '^BindAddress=(.*)$').Matches[0].Groups[1].Value.Trim()
    $f = (Select-String -Path 'C:\IBC-Live\config.ini' -Pattern '^ControlFrom=(.*)$').Matches[0].Groups[1].Value.Trim()
    Need ($p -eq '7462') "CommandServerPort=$p"
    Need ($b -eq '127.0.0.1') "BindAddress='$b'"
    Need ($f -eq '') "ControlFrom='$f' (must be empty: local host only)"
    $live = [bool](Get-NetTCPConnection -LocalPort 7462 -State Listen -ErrorAction SilentlyContinue)
    "port 7462 listening now: $live (on from the next IBC start)"
}
TC 'R2 Stop-IbcLive tries a tidy STOP before any kill; all stop sites use it' {
    $src = Get-Content (Join-Path $win 'ibkr-common.ps1') -Raw
    $fn = $src.Substring($src.IndexOf('function Stop-IbcLive'))
    Need ($fn.IndexOf("Send-IbcCommand 'STOP'") -gt 0 -and $fn.IndexOf("Send-IbcCommand 'STOP'") -lt $fn.IndexOf('taskkill')) 'STOP not before taskkill'
    foreach ($f in 'restart-live-gateway.ps1', 'weekly-touch.ps1', 'ibkr-live-login.ps1') {
        $s = Get-Content (Join-Path $win $f) -Raw
        Need ($s -notmatch 'taskkill') "$f still kills IBC directly"
    }
}
TC 'R1 wired: watchdog dispatches proving-restart.ps1; dry run decides and changes nothing' {
    $src = Get-Content (Join-Path $repo 'watchdog.ps1') -Raw
    Need ($src -match 'Test-ProvingDue' -and $src -match 'proving-restart\.ps1') 'watchdog not wired'
    $before = if (Test-Path $script:ProvingState) { Get-Content $script:ProvingState -Raw } else { '' }
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $win 'proving-restart.ps1') -DryRun | Out-Null
    Need ($LASTEXITCODE -in 0, 3) "exit $LASTEXITCODE"
    $after = if (Test-Path $script:ProvingState) { Get-Content $script:ProvingState -Raw } else { '' }
    Need ($before -eq $after) 'state file changed by -DryRun'
    (Get-Content 'C:\IBC-Live\Logs\proving-restart.log' -Tail 1 -ErrorAction SilentlyContinue)
}

# ---- 8c. independence from the Claude app (RETRO_2FA_2026-11-24 §4b) ------------------------
TC 'claude-independence: on-demand launcher tasks registered' {
    $want = @{ 'Quant Watchdog Start' = 'QuantDashboardWatchdog\.vbs'; 'Live Login' = 'ibkr-live-login-task\.vbs'; 'Live Auto-Start' = 'ibkr-live-autostart\.vbs' }
    foreach ($k in $want.Keys) {
        $t = Get-ScheduledTask -TaskPath '\IBKR\' -TaskName $k -ErrorAction SilentlyContinue
        Need $t "\IBKR\$k missing (run setup-claude-independent-launchers.ps1)"
        Need ($t.State -ne 'Disabled') "\IBKR\$k disabled"
        Need ("$($t.Actions[0].Arguments)" -match $want[$k]) "\IBKR\$k action: $($t.Actions[0].Arguments)"
    }
    $vbs = Get-Content (Join-Path $win 'ibkr-live-login-task.vbs') -Raw
    Need ($vbs -match '-Unattended') 'Live Login launcher is not unattended'
}
TC 'claude-independence: watchdog, login and autostart hand over before doing anything' {
    foreach ($c in @(@('watchdog.ps1', 'Quant Watchdog Start', 'Guard against duplicate watchdog loops'),
                     @('scripts\windows\ibkr-live-login.ps1', 'Live Login', '\$script:lock = Enter-LoginLock'),
                     @('scripts\windows\ibkr-live-autostart.ps1', 'Live Auto-Start', 'Log "=== logon autostart requested"'))) {
        $src = Get-Content (Join-Path $repo $c[0]) -Raw
        $g = $src.IndexOf('if (Test-UnderClaude)'); $first = [regex]::Match($src, $c[2]).Index
        Need ($g -ge 0) "$($c[0]): no Test-UnderClaude guard"
        Need ($src -match "Start-IbkrTask '$($c[1])'") "$($c[0]): does not hand over to \IBKR\$($c[1])"
        Need ($g -lt $first) "$($c[0]): guard comes after its lock/first action"
    }
}
TC 'claude-independence: hand-over loop brake (2nd hand-over within 120 s refused)' {
    $script:taskCalls = 0
    function Start-ScheduledTask { $script:taskCalls++ }
    $stamp = Join-Path $script:IbkrLogDir 'dispatch-zz-test-brake.txt'
    Remove-Item $stamp -ErrorAction SilentlyContinue
    try {
        Need (Start-IbkrTask 'zz test brake') 'first hand-over refused'
        Need (-not (Start-IbkrTask 'zz test brake')) 'second hand-over within 120 s allowed (loop risk)'
        Need ($script:taskCalls -eq 1) "Start-ScheduledTask called $($script:taskCalls) times"
    } finally { Remove-Item $stamp -ErrorAction SilentlyContinue; Remove-Item Function:\Start-ScheduledTask -ErrorAction SilentlyContinue }
}
TC 'claude-independence: running watchdog is not a descendant of claude.exe' {
    $id = [int](Get-Content 'D:\quant\logs\watchdog.pid'); $chain = @()
    for ($i = 0; $i -lt 15 -and $id; $i++) {
        $p = Get-CimInstance Win32_Process -Filter "ProcessId=$id" -ErrorAction SilentlyContinue
        if (-not $p) { break }; $chain += $p.Name
        Need ($p.Name -ne 'claude.exe') "watchdog runs under claude.exe: $($chain -join ' <- ')"
        $id = $p.ParentProcessId
    }
    $chain -join ' <- '
}

# ---- 8f. RETRO_2FA_TRADES_2026-12-17: A1 adapter guard, A2 proving restart off ------------------
$VPN = '00:FF:0F:2A:DD:62'; $WIFI = '68:8F:C9:22:12:F3'; $ETH = '88:AE:DD:41:09:57'
$AdTable = @(
    [pscustomobject]@{ Mac = $WIFI; Name = 'Wi-Fi 4'; Desc = 'AIC88DC USB WiFi'; IfIndex = 19; Up = $true }
    [pscustomobject]@{ Mac = $VPN; Name = 'tap'; Desc = 'TAP-Windows Adapter V9 for OpenVPN Connect'; IfIndex = 4; Up = $true }
    [pscustomobject]@{ Mac = $ETH; Name = 'eth'; Desc = 'Realtek PCIe GbE Family Controller'; IfIndex = 5; Up = $false }
    [pscustomobject]@{ Mac = '00:15:5D:95:64:72'; Name = 'wsl'; Desc = 'Hyper-V Virtual Ethernet Adapter'; IfIndex = 56; Up = $true })
# Dec 16 08:12 login on the VPN; Dec 17 05:45 restart on Wi-Fi (rejected); 08:45 login on Wi-Fi;
# 08:57 restart on the VPN (rejected). Lines as the gateway writes them (token shortened).
$AdLaunch = @(
    '2026-12-16 08:11:55.402 INFO  [JTS-MiscUlrsRequester-5] - MACNetworkInfo created <77c3ae94|00:FF:0F:2A:DD:62|10.8.0.6>.'
    '2026-12-16 08:12:14.408 INFO  [JTS-AuthDispatcherS2-18] - Converting SOFT token to TST [token=86012XXXXX..,prefix=77c3ae94|00:FF:0F:2A:DD:62TST]...'
    '2026-12-17 05:45:11.893 INFO  [JTS-MiscUlrsRequester-5] - Updating machine info [connectionAddress=/192.168.31.232]...'
    '2026-12-17 05:45:11.902 INFO  [JTS-MiscUlrsRequester-5] - MACNetworkInfo created <77c3ae94|68:8F:C9:22:12:F3|192.168.31.232>.'
    '2026-12-17 05:45:14.069 INFO  [JTS-AuthDispatcherS2-18] -  NS_AUTH_START version=52 pwd=1 soft=0 token(s)=[token=5, tokenSubtype=4[Passkey]] initialTokenType=TST authenticationType=MARKET_DATA_CONNECTION'
    '2026-12-17 05:45:14.071 INFO  [JTS-AuthDispatcherS2-18] - Authorization failed: <html>The security tokens associated with your login credentials have expired<br>(routinely)'
    '2026-12-17 08:45:40.411 INFO  [JTS-MiscUlrsRequester-5] - MACNetworkInfo created <77c3ae94|68:8F:C9:22:12:F3|192.168.31.232>.'
    '2026-12-17 08:45:59.944 INFO  [JTS-AuthDispatcherS2-18] - Converting SOFT token to TST [token=86012XXXXX..,prefix=77c3ae94|68:8F:C9:22:12:F3TST]...'
    '2026-12-17 08:57:11.859 INFO  [JTS-MiscUlrsRequester-5] - MACNetworkInfo created <77c3ae94|00:FF:0F:2A:DD:62|10.8.0.6>.'
    '2026-12-17 08:57:14.945 INFO  [JTS-AuthDispatcherS2-17] -  NS_AUTH_START version=52 pwd=1 soft=0 token(s)=[token=5, tokenSubtype=4[Passkey]] initialTokenType=TST authenticationType=MARKET_DATA_CONNECTION'
    '2026-12-17 08:57:14.948 INFO  [JTS-AuthDispatcherS2-17] - Authorization failed: <html>The security tokens associated with your login credentials have expired<br>(routinely)')
$AdCfg = Get-WeeklyConfig
$AdCfg.adapterWarnMin = 10; $AdCfg.adapterQuietStart = '23:00'; $AdCfg.adapterQuietEnd = '08:00'
function NewInc($since, $rec = $false, $pushed = $false, $last = $null) { @{ Since = $since; Recorded = $rec; Pushed = $pushed; LastPushAt = $last } }

TC 'A2: the proving restart is off by default and in the live config' {
    Need (-not (Test-ProvingEnabled @{ provingRestart = $false })) 'false reads as on'
    Need (Test-ProvingEnabled @{ provingRestart = $true }) 'true reads as off'
    Need (-not (Test-ProvingEnabled)) 'weekly-touch.json switches the proving restart ON'
}
TC 'A2: a full login does not arm a proving restart; -Force (on request) does' {
    $saved = $script:ProvingState; $script:ProvingState = Join-Path $env:TEMP "w2fa_a2_$PID.json"
    try {
        $fa = [pscustomobject]@{ kind = 'full-auth'; hkt = '2026-12-17 08:46:06 HKT'; cause = 'token-rejected' }
        Need ($null -eq (Request-ProvingRestart @($fa) ([datetime]'2026-12-17 08:48') -Cfg @{ provingRestart = $false })) 'armed while off'
        Need (-not (Test-Path $script:ProvingState)) 'state file written while off'
        $s = Request-ProvingRestart @($fa) ([datetime]'2026-12-17 21:00') -Force -Cfg @{ provingRestart = $false }
        Need ($s -and $s.status -eq 'due' -and $s.forced -and $s.dueHkt -eq '2026-12-17 21:00:00') "forced: $($s | ConvertTo-Json -Compress)"
    } finally { Remove-Item $script:ProvingState -Force -ErrorAction SilentlyContinue; $script:ProvingState = $saved }
}
TC 'A2: proving-restart.ps1 skips a state armed while switched off (before any RESTART)' {
    $src = Get-Content (Join-Path $win 'proving-restart.ps1') -Raw
    $gate = $src.IndexOf('if (-not $st.forced -and -not (Test-ProvingEnabled))')
    $send = $src.IndexOf("Send-IbcCommand 'RESTART'")
    Need ($gate -gt 0 -and $send -gt $gate) "gate at $gate, RESTART at $send"
}
TC 'A1 parser: start / login / restart-ok events with the adapter the gateway reported' {
    $ev = @(Get-LauncherAdapterEvents ($AdLaunch + '2026-12-14 05:45:16.648 INFO  [JTS-AuthDispatcherS2-17] - Converting TST token to SOFT [token=86012XXXXX..,prefix=77c3ae94|00:FF:0F:2A:DD:62ST]...'))
    Need ($ev.Count -eq 7) "events: $($ev.Count)"
    Need ((@($ev | Where-Object Kind -eq 'start').Count -eq 4) -and (@($ev | Where-Object Kind -eq 'login').Count -eq 2) -and (@($ev | Where-Object Kind -eq 'restart-ok').Count -eq 1)) 'kinds'
    Need ($ev[0].Mac -eq $VPN -and $ev[0].Ip -eq '10.8.0.6' -and $ev[2].Mac -eq $WIFI -and $ev[2].Ip -eq '192.168.31.232') 'mac/ip'
    Need ($ev[1].Kind -eq 'login' -and $ev[1].Mac -eq $VPN -and $ev[1].Ts -eq [datetime]'2026-12-16 08:12:14') 'login event'
    Need ($ev[6].Kind -eq 'restart-ok' -and $ev[6].Mac -eq $VPN) 'restart-ok event'
}
TC 'A1 labels: VPN / Wi-Fi / Ethernet / other / unknown; MAC forms normalised' {
    Need ((Get-AdapterLabel $VPN $AdTable $AdCfg) -eq 'VPN') 'tap'
    Need ((Get-AdapterLabel '68-8f-c9-22-12-f3' $AdTable $AdCfg) -eq 'Wi-Fi') 'wifi (dashes, lower case)'
    Need ((Get-AdapterLabel $ETH $AdTable $AdCfg) -eq 'Ethernet') 'eth'
    Need ((Get-AdapterLabel '00:15:5D:95:64:72' $AdTable $AdCfg) -eq 'other') 'hyper-v'
    Need ((Get-AdapterLabel 'AA:BB:CC:DD:EE:FF' $AdTable $AdCfg) -eq 'other') 'not in table'
    Need ((Get-AdapterLabel '' $AdTable $AdCfg) -eq 'unknown') 'empty'
    Need ((Format-Adapter $VPN $AdTable $AdCfg) -eq "VPN ($VPN)") (Format-Adapter $VPN $AdTable $AdCfg)
}
TC 'A1 state: token follows the last login / accepted restart; previous kept; usual = last accepted restart' {
    $saved = $script:AdapterState; $script:AdapterState = Join-Path $env:TEMP "w2fa_ad_$PID.json"
    try {
        $s = Update-AdapterState @($AdLaunch[0..1] + '2026-12-16 08:30:16.000 INFO  [JTS-AuthDispatcherS2-17] - Converting TST token to SOFT [token=8..,prefix=77c3ae94|00:FF:0F:2A:DD:62ST]...')
        Need ($s.tokenMac -eq $VPN -and $s.tokenKind -eq 'restart-ok' -and $s.usualMac -eq $VPN) "after restart-ok: $($s | ConvertTo-Json -Compress)"
        $s = Update-AdapterState $AdLaunch
        Need ($s.tokenMac -eq $WIFI -and $s.tokenHkt -eq '2026-12-17 08:45:59' -and $s.prevTokenMac -eq $VPN -and $s.usualMac -eq $VPN) "after Wi-Fi login: $($s | ConvertTo-Json -Compress)"
        $t0 = (Get-Item $script:AdapterState).LastWriteTimeUtc; Start-Sleep -Milliseconds 1100
        $null = Update-AdapterState $AdLaunch
        Need ((Get-Item $script:AdapterState).LastWriteTimeUtc -eq $t0) 'rewritten with nothing new'
        # the 05:45 restart is in a log without its login: the state supplies the token's adapter
        Need ((Get-TokenAdapterAt ([datetime]'2026-12-17 08:57:11') @() (Read-AdapterState)) -eq $WIFI) 'token at 08:57'
        Need ((Get-TokenAdapterAt ([datetime]'2026-12-17 05:45:11') @() (Read-AdapterState)) -eq $VPN) 'token at 05:45 (previous)'
    } finally { Remove-Item $script:AdapterState -Force -ErrorAction SilentlyContinue; $script:AdapterState = $saved }
}
TC 'A1 ledger: full login carries its adapter; a restart on another adapter is marked adapterMismatch' {
    $tmp = Join-Path $env:TEMP "w2fa_adl_$PID"; New-Item -ItemType Directory -Force $tmp | Out-Null
    $saved = $script:LedgerFile, $script:WeeklyState, $script:DownState, $script:AdapterState
    $script:LedgerFile = Join-Path $tmp 'l.jsonl'; $script:WeeklyState = Join-Path $tmp 's.json'; $script:DownState = Join-Path $tmp 'd.json'; $script:AdapterState = Join-Path $tmp 'a.json'
    $global:IbkrAdapterTableOverride = $AdTable; $global:IbkrNowOverride = [datetime]'2026-12-17 09:10:00'
    try {
        $ibc = @('2026-12-17 08:45:45:000 IBC: Second Factor Authentication initiated', '2026-12-17 08:46:06:000 IBC: Login has completed')
        $n = @(Update-TouchLedger -IbcLines $ibc -LauncherLines $AdLaunch)
        $fa = @($n | Where-Object kind -eq 'full-auth'); $wr = @($n | Where-Object kind -eq 'warm-restart')
        Need ($fa.Count -eq 1 -and $fa[0].adapter -eq "Wi-Fi ($WIFI)") "full-auth: $($fa | ConvertTo-Json -Compress)"
        Need ($wr.Count -eq 2) "warm restarts: $($wr.Count)"
        Need ($wr[0].verdict -eq 'rejected' -and $wr[0].adapter -eq "Wi-Fi ($WIFI)" -and $wr[0].loginAdapter -eq "VPN ($VPN)" -and $wr[0].adapterMismatch -eq $true) "05:45: $($wr[0] | ConvertTo-Json -Compress)"
        Need ($wr[1].verdict -eq 'rejected' -and $wr[1].adapter -eq "VPN ($VPN)" -and $wr[1].loginAdapter -eq "Wi-Fi ($WIFI)" -and $wr[1].adapterMismatch -eq $true) "08:57: $($wr[1] | ConvertTo-Json -Compress)"
        Need (-not (Test-Path $script:AdapterState)) 'an injected-line scan wrote the adapter state'
        # same adapter at login and restart -> no mismatch flag
        $same = @($AdLaunch[0..1] + '2026-12-16 21:00:11.000 INFO  [T] - MACNetworkInfo created <77c3ae94|00:FF:0F:2A:DD:62|10.8.0.6>.' +
            '2026-12-16 21:00:14.000 INFO  [T] -  NS_AUTH_START version=52 pwd=1 soft=0 initialTokenType=TST x')
        Remove-Item $script:LedgerFile -Force
        $w2 = @(Update-TouchLedger -IbcLines @() -LauncherLines $same | Where-Object kind -eq 'warm-restart')
        Need ($w2.Count -eq 1 -and $w2[0].verdict -eq 'accepted' -and $w2[0].adapterMismatch -eq $false) "same adapter: $($w2 | ConvertTo-Json -Compress)"
    } finally {
        $global:IbkrAdapterTableOverride = $null; $global:IbkrNowOverride = $null
        $script:LedgerFile, $script:WeeklyState, $script:DownState, $script:AdapterState = $saved; Remove-Item $tmp -Recurse -Force
    }
}
TC 'A1 guard: Dec 16 replay -- VPN off 22:32 -> ledger line + ONE push at 22:42, nothing after' {
    $d = Get-AdapterGuardAction ([datetime]'2026-12-16 22:32') $VPN $WIFI (NewInc $null) $AdCfg
    Need ($d.State -eq 'mismatch' -and $d.Since -eq [datetime]'2026-12-16 22:32' -and -not $d.Record -and -not $d.Push) "first look: $($d | ConvertTo-Json -Compress)"
    $d = Get-AdapterGuardAction ([datetime]'2026-12-16 22:41') $VPN $WIFI (NewInc ([datetime]'2026-12-16 22:32')) $AdCfg
    Need (-not $d.Record -and -not $d.Push) '9 min: too early'
    $d = Get-AdapterGuardAction ([datetime]'2026-12-16 22:42') $VPN $WIFI (NewInc ([datetime]'2026-12-16 22:32')) $AdCfg
    Need ($d.Record -and $d.Push -and $d.Minutes -eq 10) "10 min: $($d | ConvertTo-Json -Compress)"
    $d = Get-AdapterGuardAction ([datetime]'2026-12-16 22:43') $VPN $WIFI (NewInc ([datetime]'2026-12-16 22:32') $true $true ([datetime]'2026-12-16 22:42')) $AdCfg
    Need (-not $d.Record -and -not $d.Push) 'second push / second ledger line'
}
TC 'A1 guard: night (23:00-08:00) records but does not push; 08:00 pushes if it still differs' {
    $d = Get-AdapterGuardAction ([datetime]'2026-12-16 23:40') $VPN $WIFI (NewInc ([datetime]'2026-12-16 23:30')) $AdCfg
    Need ($d.Record -and -not $d.Push) "23:40: $($d | ConvertTo-Json -Compress)"
    $d = Get-AdapterGuardAction ([datetime]'2026-12-17 07:59') $VPN $WIFI (NewInc ([datetime]'2026-12-16 23:30') $true) $AdCfg
    Need (-not $d.Record -and -not $d.Push) '07:59 pushed'
    $d = Get-AdapterGuardAction ([datetime]'2026-12-17 08:00') $VPN $WIFI (NewInc ([datetime]'2026-12-16 23:30') $true) $AdCfg
    Need (-not $d.Record -and $d.Push) "08:00: $($d | ConvertTo-Json -Compress)"
}
TC 'A1 guard: weekend hold and the 3 h gap suppress the push; no reading changes nothing; match ends it' {
    $inc = NewInc ([datetime]'2026-12-19 10:00')
    Need (-not (Get-AdapterGuardAction ([datetime]'2026-12-19 10:15') $VPN $WIFI $inc $AdCfg $true).Push) 'pushed in the weekend hold'
    Need ((Get-AdapterGuardAction ([datetime]'2026-12-19 10:15') $VPN $WIFI $inc $AdCfg $true).Record) 'not recorded in the weekend hold'
    Need (-not (Get-AdapterGuardAction ([datetime]'2026-12-16 15:00') $VPN $WIFI (NewInc ([datetime]'2026-12-16 14:45') $false $false ([datetime]'2026-12-16 13:00')) $AdCfg).Push) 'pushed 2 h after the last push'
    Need ((Get-AdapterGuardAction ([datetime]'2026-12-16 16:00') $VPN $WIFI (NewInc ([datetime]'2026-12-16 14:45') $true $false ([datetime]'2026-12-16 13:00')) $AdCfg).Push) 'no push 3 h after the last one'
    $u = Get-AdapterGuardAction ([datetime]'2026-12-16 15:00') $VPN '' (NewInc ([datetime]'2026-12-16 14:45')) $AdCfg
    Need ($u.State -eq 'unknown' -and $u.Since -eq [datetime]'2026-12-16 14:45' -and -not $u.Record -and -not $u.Push) "no route: $($u | ConvertTo-Json -Compress)"
    Need ((Get-AdapterGuardAction ([datetime]'2026-12-16 15:00') '' $WIFI (NewInc $null) $AdCfg).State -eq 'unknown') 'no token adapter'
    $ok = Get-AdapterGuardAction ([datetime]'2026-12-16 15:05') $VPN $VPN (NewInc ([datetime]'2026-12-16 14:45') $true $true) $AdCfg
    Need ($ok.State -eq 'ok' -and $ok.Restored -and $ok.Minutes -eq 20 -and $null -eq $ok.Since) "restored: $($ok | ConvertTo-Json -Compress)"
    $blip = Get-AdapterGuardAction ([datetime]'2026-12-16 14:47') $VPN $VPN (NewInc ([datetime]'2026-12-16 14:45')) $AdCfg
    Need ($blip.State -eq 'ok' -and -not $blip.Restored) 'a 2-min blip counted as an incident'
    Need ((Get-AdapterGuardAction ([datetime]'2026-12-16 15:00') $VPN $VPN (NewInc $null) $AdCfg).State -eq 'ok') 'steady state'
}
TC 'A1 warning text: VPN off / VPN on / other change, with the restart time' {
    $a = Get-AdapterMismatchText 'VPN' 'Wi-Fi' '2026-12-16 08:12:14' 345
    Need ($a -match 'the VPN is OFF' -and $a -match '05:45 restart' -and $a -match 'back on') $a
    $b = Get-AdapterMismatchText 'Wi-Fi' 'VPN' '2026-12-17 08:45:59' 345
    Need ($b -match 'the VPN is ON' -and $b -match 'logged in with it OFF') $b
    $c = Get-AdapterMismatchText 'Wi-Fi' 'Ethernet' '' -1
    Need ($c -match 'from Wi-Fi to Ethernet' -and $c -match 'next daily restart') $c
    Need (($a + $b + $c) -notmatch '[^\x20-\x7E]') 'non-ASCII in a push text'
}
TC 'A1 incident survives a watchdog restart (read back from the ledger)' {
    $rows = @(
        [pscustomobject]@{ kind = 'adapter-mismatch'; id = 'adapter-mismatch:20261216T100000'; hkt = '2026-12-16 10:10:00 HKT'; sinceHkt = '2026-12-16 10:00:00 HKT'; pushed = $true }
        [pscustomobject]@{ kind = 'adapter-end'; hkt = '2026-12-16 10:30:00 HKT'; sinceHkt = '2026-12-16 10:00:00 HKT'; end = 'matched' }
        [pscustomobject]@{ kind = 'full-auth'; hkt = '2026-12-16 20:00:00 HKT' })
    $i = Get-AdapterIncidentFromLedger $rows
    Need ($null -eq $i.Since -and -not $i.Recorded -and $i.LastPushAt -eq [datetime]'2026-12-16 10:10:00') "closed: $($i | ConvertTo-Json -Compress)"
    $rows += [pscustomobject]@{ kind = 'adapter-mismatch'; id = 'adapter-mismatch:20261216T233000'; hkt = '2026-12-16 23:40:00 HKT'; sinceHkt = '2026-12-16 23:30:00 HKT'; pushed = $false }
    $i = Get-AdapterIncidentFromLedger $rows
    Need ($i.Since -eq [datetime]'2026-12-16 23:30:00' -and $i.Recorded -and -not $i.Pushed) "open, not pushed: $($i | ConvertTo-Json -Compress)"
    $rows += [pscustomobject]@{ kind = 'adapter-mismatch'; id = 'adapter-mismatch:20261216T233000:push'; hkt = '2026-12-17 08:00:00 HKT'; sinceHkt = '2026-12-16 23:30:00 HKT'; pushed = $true }
    $i = Get-AdapterIncidentFromLedger $rows
    Need ($i.Pushed -and $i.LastPushAt -eq [datetime]'2026-12-17 08:00:00') "open, pushed: $($i | ConvertTo-Json -Compress)"
    Need ($null -eq (Get-AdapterIncidentFromLedger @()).Since) 'empty ledger'
}
TC 'A1 boot wait: Dec 15 replay -- gateway waits for the VPN instead of logging in on Wi-Fi' {
    $w = Get-BootVpnWait 15 'Wi-Fi' $true 'VPN' 180
    Need (-not $w.Go -and $w.Note -match 'waiting for the VPN') "15 s: $($w | ConvertTo-Json -Compress)"
    Need (-not (Get-BootVpnWait 60 'Wi-Fi' $true 'VPN' 180).Go) '60 s: gave up'
    $g = Get-BootVpnWait 75 'VPN' $true 'VPN' 180
    Need ($g.Go -and $g.Note -match 'VPN is up') "75 s VPN up: $($g | ConvertTo-Json -Compress)"
    $t = Get-BootVpnWait 180 'Wi-Fi' $true 'VPN' 180
    Need ($t.Go -and $t.Note -match 'did not come up within 180s' -and $t.Note -match 'Wi-Fi') "timeout: $($t | ConvertTo-Json -Compress)"
}
TC 'A1 boot wait: no VPN client -> 45 s; no network yet -> keeps waiting; usual Wi-Fi -> 90 s; 0 = off' {
    Need (-not (Get-BootVpnWait 30 'Wi-Fi' $false '' 180).Go) 'gave up before 45 s'
    Need ((Get-BootVpnWait 45 'Wi-Fi' $false '' 180).Go) 'still waiting with no VPN client'
    Need (-not (Get-BootVpnWait 60 '' $false '' 180).Go) 'launched with no route to IBKR'
    Need ((Get-BootVpnWait 180 '' $false '' 180).Go) 'never launches without a network'
    Need (-not (Get-BootVpnWait 80 'Wi-Fi' $true 'Wi-Fi' 180).Go) 'usual Wi-Fi: gave up before 90 s'
    Need ((Get-BootVpnWait 90 'Wi-Fi' $true 'Wi-Fi' 180).Go) 'usual Wi-Fi: waited past 90 s'
    Need ((Get-BootVpnWait 0 'Wi-Fi' $true 'VPN' 0).Go) 'bootVpnWaitSec=0 still waits'
    Need ((Get-BootVpnWait 0 'VPN' $true 'VPN' 180).Go) 'VPN already up but waiting'
}
TC 'A1 wiring: autostart waits before it launches; watchdog runs the guard; login logs the adapter' {
    $a = Get-Content (Join-Path $win 'ibkr-live-autostart.ps1') -Raw
    Need ($a.IndexOf('Get-BootVpnWait') -gt 0 -and $a.IndexOf('Get-BootVpnWait') -lt $a.IndexOf('start_hidden.vbs')) 'autostart: wait is not before the launch'
    $w = Get-Content (Join-Path $repo 'watchdog.ps1') -Raw
    Need ($w -match 'Get-AdapterGuardAction' -and $w -match "kind = 'adapter-mismatch'" -and $w -match 'gateway:adapter') 'watchdog: guard missing'
    $l = Get-Content (Join-Path $win 'ibkr-live-login.ps1') -Raw
    Need ($l.IndexOf('adapter guard: this login will be tied to') -lt $l.IndexOf('start_hidden.vbs')) 'login: adapter not logged before the launch'
}
TC 'A1 live: the route to IBKR resolves to a known adapter (skipped when offline)' {
    $r = Get-RouteAdapter
    if (-not $r.Peer) { return 'no DNS answer for the IBKR server -- skipped' }
    if (-not $r.Mac) { return "no route to $($r.Peer) -- skipped" }
    Need ((Get-AdapterLabel $r.Mac) -in 'VPN', 'Wi-Fi', 'Ethernet') "route adapter $($r.Mac) has label $(Get-AdapterLabel $r.Mac)"
    Format-Adapter $r.Mac
}

# ---- 9. live health --------------------------------------------------------------------------
TC 'watchdog alive and logging in HKT' {
    $wpid = Get-Content 'D:\quant\logs\watchdog.pid' -ErrorAction Stop
    Need (Get-Process -Id $wpid -ErrorAction SilentlyContinue) "pid $wpid not running"
    $last = Get-Content 'D:\quant\logs\watchdog.log' -Tail 1
    Need ($last -match '^(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d) HKT ') "last line not HKT-stamped: $last"
    $age = ((Get-HktNow) - [datetime]$Matches[1]).TotalMinutes
    Need ($age -ge -1) "last HKT stamp is ${age} min in the future (clock/zone wrong)"
    # The watchdog logs on state CHANGES only, so a quiet log (e.g. weekend hold) is normal.
    # Liveness = the process is still burning CPU across two of its 20 s cycles.
    $c0 = (Get-Process -Id $wpid).TotalProcessorTime; Start-Sleep -Seconds 45
    $c1 = (Get-Process -Id $wpid).TotalProcessorTime
    Need ($c1 -gt $c0) "pid $wpid used no CPU in 45 s (hung?)"
    "pid $wpid cycling; last log line {0:N0} min ago" -f $age
}
TC 'handshake negative on a closed port' { Need (-not (Test-IbApiHandshake -HostName '127.0.0.1' -Port 65530 -TimeoutSec 2)) 'true on closed port' }
TC 'API relay listening on 0.0.0.0:4003' { Need ([bool](Get-NetTCPConnection -LocalPort 4003 -State Listen -ErrorAction SilentlyContinue | Where-Object LocalAddress -eq '0.0.0.0')) 'no listener' }

$fails = @($script:R | Where-Object Status -eq 'FAIL').Count
Write-Host ("WEEKLY2FA_RESULT pass={0} fail={1}" -f (@($script:R).Count - $fails), $fails)
exit $fails
