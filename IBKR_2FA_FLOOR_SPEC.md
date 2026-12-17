# IBKR 2FA floor spec: get the LIVE gateway down to 1 YubiKey touch a week (2FA_FLOOR)

Status: **F4 BUILT 2026-12-03** (user: "Yes, build F4"): R1 proving restart, R2 tidy stop, P1-a
prompt only when present. See §6. The other decisions (F1–F3, F5–F7) are still open.
**P1-a amended 2026-12-04** (`RETRO_RELOGIN_2026-12-04.md` S1–S4, user: "Yes, build S1–S4"): see §2.5 and §7.
**Superseded in part 2026-12-17** (`RETRO_2FA_TRADES_2026-12-17.md`): the "first restart" theory of §1.3 is
wrong. IBKR rejects a restart token when the network adapter differs from the login's (VPN on/off). The
**R1 proving restart is switched OFF** (A2), F5 (dedicated username) is withdrawn, and an adapter guard (A1)
is built instead. R2 tidy stop and P1-a stay.

User ask, 2026-12-03: "also make sure no need 2fa as less frequent as possible, retro and suggest spec, i
thought it just need once 1 week?!"

This builds on `IBKR_WEEKLY_2FA_SPEC.md` (WEEKLY_2FA, shipped 2026-11-21). It closes WEEKLY_2FA's gate G1
and decides what comes next. Evidence comes from:
- `C:\IBC-Live\Logs\touch-ledger.jsonl` (Nov 21 → Dec 3);
- `C:\Jts-Live\launcher.*.log`;
- the IBC logs;
- the Windows System log (Kernel-Power 41, WER bugchecks);
- IBKR's page "Auto Restart Considerations" (updated Oct 8, 2025).

All times are HKT.

## 0. The short answer

**You're right: IBKR itself only needs one touch a week.** IBKR's page says the weekly token reset is
"each Sunday at 1:00 am ET", and auto-restart then needs "manual authentication once a week". Our Sunday
20:35 touch covers that.

**Every other touch is caused by something on our side, or is unexplained. None of them is required by
IBKR.**

The ledger since WEEKLY_2FA shipped: **9 full logins in 2 weeks (4.5/week)**, against 5.9/week before. Of
those, 2 were planned and 7 were not:

| Cause | Touches | Share | What fixes it |
|---|---|---|---|
| **The PC went down** (crash or power) | 2 (Dec 1, Dec 2/3) | 29% | §2.1, §2.2: blue-screen fix first, then a UPS |
| **IBKR rejected the daily restart token** | 2 (Nov 24, Dec 2) | 29% | §2.3: it hits only the *first* restart after a full login |
| **Maintenance day** (gateway closed, no process, version upgrade) | 3 (Nov 25) | 43% | §2.4: offline gateway build, maintenance only in the weekly window |

**The biggest new finding: most "power losses" were not power losses.**
- Of the 11 unexpected shutdowns since Sep 27, **6 were Windows blue-screen crashes**:
  - 4 × `0x1A MEMORY_MANAGEMENT`, all with the same sub-code `0x1240`;
  - 1 × `0x1E`;
  - 1 × `0x3B` (WER named the AMD graphics driver `amdkmdag.sys`).
- **1 was a forced power-off with the power button** (Dec 1 21:43, `PowerButtonTimestamp` set). That's
  most likely a frozen PC that was held off.
- **Only 4 have no crash code**, so they could be real power cuts.

A UPS fixes at most 4 of the 11. The crashes are the bigger lever.

## 1. Retro: why it isn't 1/week yet

### 1.1 The ledger, Nov 21 → Dec 3

| # | When | Ledger cause | Real cause | Planned? |
|---|---|---|---|---|
| 1 | Mon 23 Nov 21:20 | gateway-closed | That week's weekly touch (it landed Monday) | yes |
| 2 | Tue 24 Nov 19:14 | token-rejected | The 05:45 token was rejected. It was the first restart after #1. `Existing session detected` that night (IBKR Mobile on the same username) | no |
| 3 | Wed 25 Nov 16:39 | gateway-closed | Maintenance day | no |
| 4 | Wed 25 Nov 16:53 | no-process | Maintenance day | no |
| 5 | Wed 25 Nov 23:47 | gateway-upgrade | Gateway auto-upgrade to 1051, **during US RTH** | no |
| 6 | Sun 29 Nov 20:36 | weekly-touch | The planned touch | yes |
| 7 | Tue 1 Dec 21:49 | power-loss | **Forced power-off with the power button** at 21:43 (a hang, most likely) | no |
| 8 | Wed 2 Dec 20:34 | token-rejected | The 05:45 token was **rejected 8 h after it was issued**. It was the first restart after #7. Then 13 unanswered 2FA prompts, hourly 08:00 → 20:34 | no |
| 9 | Thu 3 Dec 21:50 | unknown | Shutdown with no crash code (power cut or hard hang) around Wed 21:07. Then the PC sat at the sign-in screen for 24 h | no |

Daily restarts in the same period: **7 recorded, 2 rejected.**
- First restarts after a full login: 4. **2 were rejected** (Nov 24, Dec 2) and 2 accepted (Nov 26,
  Nov 30).
- Restarts that followed an accepted restart: 3 (Nov 27, 28, 29), **all accepted**.
- The Dec 1 05:45 restart has no record: its launcher log was lost in the crash. The gateway was up that
  day, so it was accepted.

### 1.2 Gate G1 fails, so WEEKLY_2FA's own rule triggers E1

WEEKLY_2FA §3.6 said: "≤1 rejection per 2 weeks → done; otherwise → experiments E1/E2." We saw **2
rejections in 12 days**, so G1 fails.

### 1.3 The token-rejection pattern: it is always the first restart after a full login

The rejection message is IBKR's `The security tokens ... have expired (routinely)`. It is not about token
age:
- Dec 2: the token was minted at 21:48:47 and rejected at 05:45:16, **8 h later**.
- The launcher log shows **no disconnects** between those two points.
- **No `Existing session detected`** was logged.

| Rejection | Full login it followed | Prior session ended by |
|---|---|---|
| Nov 2 | Nov 1 20:37 cold restart | Sunday kick / cold restart |
| Nov 3 | Nov 2 21:10 | killed after a rejection |
| Nov 5 | Nov 4 22:35 | power loss + reboot |
| Nov 6 | Nov 6 19:20 (70 min earlier) | sleep |
| Nov 20 | Nov 19 21:48 | 3 reboots |
| Nov 24 | Nov 23 21:20 | gateway closed (+ IBKR Mobile login) |
| Dec 2 | Dec 1 21:49 | forced power-off |

- **Each of the 7 IBKR-side rejections was the first daily restart after a full login.** (Oct 23 is left
  out: that was a collision with the router reboot.)
- **No restart that came after an already-accepted restart has ever been rejected.** Once a token has
  survived one restart, it has always lasted until Sunday.
- Accepted first restarts happened too:
  - Nov 26, after a clean upgrade stop;
  - Nov 30, after the Sunday reset;
  - Oct 24.

So the cost of any unplanned full login is really **1 touch + a ~70% chance of a second touch the next
morning**, and that second touch comes with a dark day (Dec 2: dark 05:45 → 20:34).

Hypotheses, none proven:
- **H5: the prior session was never cleanly ended.** After a crash or kill, IBKR's server still holds the
  old session. When it times out, the new session's restart token is revoked with it. This fits 6 of 7.
  The 7th (Nov 2) followed a Sunday-kick mess.
- **H1: a competing login on the same username** (phone or Client Portal). This is proven for Nov 24. For
  Dec 2, did you open IBKR Mobile or the web after the crash on Tue evening? If so, it fits.
- IBKR "rare case" revocation (its own page mentions this).

### 1.4 Other things that made it worse

- **Dark-day prompts.** After the Dec 2 rejection, the watchdog started a new 2FA login every hour from
  08:00 to 20:34 (13 prompts, each timing out after 7–15 min) while nobody was at the PC. That is noise,
  and it uses up IBKR's failed-login budget.
- **The auto-updating gateway.** We run the `channel=latest` build, which checks for updates at every
  start. IBKR: "auto-restart works best with OFFLINE versions". Nov 25 #5 was an auto-upgrade touch during
  RTH.
- **The ledger cause is wrong for #9** (`unknown`). See fix F7 in RETRO_2FA_2026-12-03.

## 2. Design

The order is by touches saved per week, cheapest first.

### 2.1 P0: Stop the blue screens (user + me, no code)

6 of 11 unexpected shutdowns were crashes. The repeated `0x1A / 0x1240` suggests memory corruption: RAM, or
a kernel driver (the AMD graphics driver was named once).

1. **Read the minidumps.** `C:\Windows\Minidump` needs admin. You run one elevated command and I analyse
   the result. Name the faulting module before buying anything.
2. **Update the AMD graphics driver** (`amdkmdag.sys`), or switch to the basic display driver. This is a
   headless gateway box and doesn't need GPU acceleration.
3. **Windows Memory Diagnostic** (extended, one overnight). The RAM is 2 × 16 GB Micron DDR4-3200, already
   at the rated speed. If it fails, reseat or replace a module.
4. Watch for **0 bugchecks across 4 weeks** (`WER-SystemErrorReporting` events).

### 2.2 P0: Power and hangs (user, hardware)

- **UPS (D5, open since WEEKLY_2FA).** It covers the 4 shutdowns with no crash code. Even a small
  line-interactive unit will do.
- **A hang shouldn't need the power button.** Enable the Windows watchdog or an auto-reboot after a
  bugcheck (`AutoReboot=1` is the default; check it). The boot task from F6b then brings everything back.
- **Power plan (D6):** no sleep, hibernate or fast startup on AC. This is a one-time elevated
  `powercfg`.

### 2.3 P1: Make the risky first restart cost no darkness, and test whether it can cost no touch

Because only the first restart after a full login gets rejected:

**R1. A proving restart while you're still at the PC.** After every unplanned full login, the login script
schedules one IBC restart **10 minutes later**, using IBC's command-server `RESTART` (needs
`CommandServerPort` on localhost only; check that IBC 3.24.2 supports it) or the gateway's own restart
path.
- **Accepted** → the token has passed its risky first restart. By the history above, it should then last
  until Sunday. The 05:45 restart becomes the safe second one.
- **Rejected** → the touch happens **now, while you're there**, instead of 05:45 + a dark day + 13 dead
  prompts.
- This doesn't add touches: a rejected token would have cost one anyway. It only moves it to when you're
  at the PC.
- It's also the **experiment that tells H5 from H1**: does a restart only 10 minutes later also get
  rejected?
- ~~Skip it for the planned Sunday touch.~~ **As built, it runs after every full login,** including the
  planned one. The Nov 23 weekly login was followed by a rejection on Nov 24. On a Sunday the user is
  present, so an accepted proving restart costs nothing.

**R2. Clean session end before every planned stop.** Maintenance, upgrades and `safe-reboot.ps1` close the
gateway with IBC `STOP` (logoff) and never with a kill. That tests H5 the other way round.

**R3. E1, the dedicated gateway username (WEEKLY_2FA D7: "only if G1 fails". G1 has now failed).**
- In Client Portal, add a second user for the gateway on the same account. Register the same YubiKey as
  its passkey.
- Your phone and web logins then can't compete with the gateway's session (proven for Nov 24).
- It also lets you keep IBKR Mobile open without worrying about it.
- This is your step in IBKR. I then change `config.ini` `IbLoginId`.

**R4. E2, the cheap one:** for 2 weeks, note when you open IBKR Mobile or the web. I'll correlate it with
the ledger.

### 2.4 P1: No maintenance touches

- **Install the offline IB Gateway 1051 build** (no auto-update) next to the current one. Point IBC at it,
  and upgrade only on purpose inside the Sunday window. This removes Nov 25-type upgrade touches, and
  follows IBKR's own advice above.
- **Maintenance rule.** Any work that stops the gateway goes in the weekly window (Sun 20:35, right before
  the touch). Otherwise `safe-reboot.ps1` asks first and records an `unplanned: maintenance` ledger line.
  The Nov 25 day cost 3 touches.

### 2.5 P1: No pointless prompts

**P1-a. Prompt only when someone is at the PC.**
- When a login is needed outside the weekly window, the watchdog sends **one** critical push. It then
  starts a 2FA prompt **only when the desktop sees recent input** (`GetLastInputInfo` < 2 min), or when
  you reply to the push.
- Before US open (22:30 winter / 21:30 summer), the push escalates every 30 min. It doesn't launch more
  prompts at an empty desk.
- Dec 2 would have been: 1 push at 05:46, reminders, then one prompt at 20:3x when you sat down. Not 13
  timed-out prompts.

**P1-b.** Under P1-a, the hourly relaunch only runs while someone is present.

**Amended 2026-12-04 (RETRO_RELOGIN_2026-12-04, built, §7).** The idle time alone read 0.0 s all morning on
Dec 4 and a locked, empty desk got 25 launch decisions. Now:
- **S1:** the quiet window (05:00–08:00) is silent again: no prompt and no page; only a YubiKey insert
  launches.
- **S2:** "present" = the session is **not locked** (no `LogonUI.exe` in it) **and** input in the last
  2 min. After **2 auto-prompts with no touch, or 1 whose passkey dialog never appeared**, auto-prompts stop
  for the incident. One page asks you to **unplug and replug the YubiKey** (or double-click *IBKR Live
  Login*). A replug is detected even if it is faster than the 20 s poll (the key's last-arrival stamp
  changes), and starts the login at once.
- **S3:** at least 30 min between auto-prompts. A prompt that is still pending is adopted, never cleared
  (that was already so).
- **S4:** `passkey-helper.log` is stamped in HKT.

### 2.6 P2: Accounting (already listed)

- Fix F7: ledger cause from `LastBootUpTime`, Kernel-Power 41 and the WER bugcheck. Causes become `crash`,
  `power-button`, `power-loss` or `reboot`, not `unknown`.
- A weekly ledger report: touches split planned / ours / IBKR, plus the first-restart verdict for each
  full login.

### 2.7 Rejected

- **E3, the staged token on disk (WEEKLY_2FA D8).** Still an option, but it handles a bearer token and only
  helps reboots. With §2.1 and §2.2, reboots should be rare. Revisit only if crashes continue after them.
- **Windows auto sign-in.** It reduces darkness, not touches. It's covered by RETRO_2FA_2026-12-03 F6.
- **Disabling the daily restart.** IBKR requires a daily restart or logoff.

## 3. Expected result

| Step | Touches/week |
|---|---|
| Today (Nov 21 → Dec 3) | 4.5 |
| + §2.4 (no maintenance touches) | ~3 |
| + §2.1/§2.2 (box stays up) | ~1.5: the weekly touch + the odd token rejection |
| + §2.3 R1/R3 (rejections either moved to while you're present, or gone if H1) | **1, plus a rare IBKR "security reasons" revocation** |

**Honest caveat.** If H5 is true and the box never goes down, rejections disappear by themselves:
rejections only follow unplanned full logins, and those then stop happening. If neither H5 nor H1 holds,
expect about 1 rejection a month, but at a time you're present (R1).

## 4. Acceptance

1. **4 consecutive weeks:** exactly 1 planned touch a week, and 0 touches from crash, maintenance or
   upgrade.
2. **0 bugchecks** in the same 4 weeks.
3. **Every unplanned full login has a proving-restart verdict** in the ledger. No 05:45 rejection after an
   accepted proving restart.
4. **No 2FA prompt is launched** while the desktop has been idle for more than 10 min, except at the
   planned Sunday touch.

## 5. Decisions for you

| # | Decision | Recommendation |
|---|---|---|
| F1 | Run one elevated command so I can read the 6 crash dumps (§2.1) | **yes, first.** It's free and decides what to fix |
| F2 | AMD driver update / basic display driver + overnight memory test | yes, after F1 |
| F3 | UPS (D5) | yes. It covers the 4 non-crash shutdowns |
| F4 | Build R1 (proving restart) + R2 (clean stop) + P1-a (prompt only when present) | **yes.** Code only, no IBKR change |
| F5 | E1: a dedicated IBKR gateway username | yes. G1 failed. Your step in Client Portal |
| F6 | Offline gateway build, upgrades only in the Sunday window (§2.4) | yes. I need your OK to download the IBKR installer |
| F7 | Did you hold the power button on Tue 1 Dec ~21:43, and open IBKR Mobile or the web that evening? | tells H5 and H1 apart for Dec 2 |

## 6. Implementation record: F4 (2026-12-03, ~22:40 HKT)

**IBC config** (`C:\IBC-Live\config.ini`, backup `config.ini.bak-20261203`):
- `CommandServerPort=7462`, `BindAddress=127.0.0.1`, `ControlFrom=` (local host only);
- **it takes effect at the next IBC start, the Dec 4 05:45 daily restart.** Changing the file doesn't touch
  the running session.
- IBC 3.24.2's `RESTART` (`RestartTask`) sets the gateway's auto-restart time a minute ahead. So it is the
  same token-reuse path as the 05:45 restart. `STOP` (`StopTask`) closes via the gateway's File > Close.
  Replies are `OK …` / `ERROR …`.

**`scripts/windows/ibkr-common.ps1`:**
- `Send-IbcCommand`: a TCP client for the command server. A closed port returns `refused`.
- **`Stop-IbcLive` (R2):** a tidy `STOP` first, waiting up to 60 s, then the old kill as a fallback.
  `$script:LastStopHow` records `tidy` / `killed (command server: refused)` / `tidy-timeout`. It is used by
  the login script (clearing a dead session), the weekly-touch conditional cold, and
  `restart-live-gateway.ps1`. The last one no longer kills directly.
- **Presence (P1-a):** `Get-IdleSeconds` (`GetLastInputInfo`; the watchdog and login tasks run
  interactively) and `Test-UserPresent`.
- **`Get-GatewayDownAction`** takes a new `$Present` argument:
  - absent → it still pages, but never launches a prompt. The note reads "nobody at the PC";
  - present inside the quiet window → it launches the prompt with no page;
  - key-absent and key-inserted rules are unchanged.
- **Proving restart (R1):**
  - `Request-ProvingRestart` arms `C:\IBC-Live\Logs\proving-restart.state.json` (due = login + 10 min).
    It is called from `Update-TouchLedger` on real scans only.
  - `Test-ProvingDue`.
  - `Get-ProvingDecision`, a pure function with this order:
    1. expired (due + 2 h) → skip;
    2. weekend hold → skip;
    3. 2 proving restarts already in 24 h → skip;
    4. the 05:45 restart is < 60 min away → skip;
    5. US market hours → wait;
    6. not logged in → wait;
    7. a login run is active / IBC is starting → wait;
    8. idle > 10 min → wait;
    9. otherwise run.
  - `Test-UsRth` uses **New York time, DST-aware** (09:25–16:05 ET), not a fixed HKT window. Most unplanned
    logins are around 21:xx HKT, before the 22:30 winter open.
  - Warm-restart ledger lines now carry `trigger=daily|proving`.

**`scripts/windows/proving-restart.ps1` (new, single instance):**
- It waits for the decision, toasts "stay at the PC 3 min", archives the logs, and sends `RESTART`.
- It reads the TST verdict from `launcher.log`, waiting up to 8 min.
- **accepted** → a toast + a digest line.
- **rejected/transient** → a toast + a critical page + it launches `ibkr-live-login.ps1 -Unattended -Reason
  proving-rejected` at once.
- Every outcome becomes a `proving-restart` ledger line. Log: `C:\IBC-Live\Logs\proving-restart.log`.
- `-DryRun` decides and changes nothing.

**`watchdog.ps1`:**
- Every ~1 min it dispatches `proving-restart.ps1` when one is due and not already running.
- It passes presence to the down policy. When someone arrives at the PC, they get a prompt even inside the
  hourly re-prompt freeze.
- An absent user's page says "sit at the PC (move the mouse) and the passkey prompt starts".
- The watchdog was restarted via `\IBKR\Quant Watchdog Start` at 22:38 HKT to load this code. The gateway
  was untouched.

**Tests:** `test-weekly2fa.ps1` §8d adds 16 checks: presence, the Dec 2 replay (0 prompts to an empty desk,
was 13), the proving decision and arming, a fake-server `Send-IbcCommand` test, config, R2 ordering, and
the wiring. **75/75 pass.** The Nov 24 F4 replay now states "absent" explicitly, because a present user in
the quiet window now gets the prompt by design.

**Not verified yet:**
- the command server coming up at Dec 4 05:45 (check `Get-NetTCPConnection -LocalPort 7462` and the IBC
  log's `CommandServer started`);
- a real `RESTART` and a real tidy `STOP`;
- after the first real proving restart, that IBC re-applies `AutoRestartTime=05:45`. The script logs
  `Setting auto-restart time to` lines. If it stays at the proving minute, next day's restart moves. Check
  it once.

The first live run comes after the next full login, at the latest the Sunday Dec 6 20:35 touch (proving
restart ~20:46).

## 7. Implementation record: S1–S4 (2026-12-04, ~19:30 HKT)

From `RETRO_RELOGIN_2026-12-04.md` §4.

- **`ibkr-common.ps1`**
  - `Get-GatewayDownAction` gains `-AwaitReplug` and `-GapOk`:
    - quiet window: nothing unless a key insert;
    - awaiting a replug: no launch; checkpoint pages are `Kind='replug'`;
    - gap not met: no launch, even on a checkpoint page.
  - New `Test-SessionLocked` (`LogonUI.exe` in this session); `Test-UserPresent` returns false while locked.
  - New `Test-AwaitReplug`, `Test-HelperNoDialogSince` (HKT-stamped lines only) and `Get-YubiKeyArrival`
    (`DEVPKEY_Device_LastArrivalDate`).
- **`watchdog.ps1`**
  - Per incident: `$gwAutoPrompts`, `$gwFirstPromptAt`, `$gwAwaitReplug`, `$gwKeyArrival`; all reset on
    recovery and at a new incident.
  - `$promptGapCycles = 90` (30 min) after every launch.
  - A replug is fed in as a key insert.
  - The switch to awaiting a replug sends one `replug` page, or waits for the 08:00 checkpoint inside the
    quiet window.
- **`ibkr-passkey-helper.ps1`:** HKT stamps (`... HKT message`).
- **`test-weekly2fa.ps1`:** new §8e (8 checks, including the Dec 4 replay → 1 prompt + 2 pages, then a
  replug launches) and the helper added to the parse checks. **84/84 pass.**
- The watchdog was restarted via Task Scheduler at 19:28 HKT (pid 30408); the gateway was untouched.
- **Not yet verified live:** that `LogonUI.exe` is present while this PC is locked (Windows 11 build 26300),
  and a real replug-to-launch. If the lock check misses, the 2-prompt cap still bounds the noise.
