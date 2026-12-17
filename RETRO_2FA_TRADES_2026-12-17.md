# Retro + suggested spec: why 2FA is still frequent, and why it trades so little (2026-12-17)

User, 2026-12-17: "retro why 2fa so frequent, also trade so less, research best ways, suggest spec".

All times HKT. Windows itself is now on HKT too (it was on EST until about Dec 14).

Status: **A1 + A2 BUILT 2026-12-17, ~21:30 HKT** (user: "Yes, build A1+A2"). See §8. The user also asked
for backtests of the trade settings first (B3, B4 and the other settings); results are reported separately.
Everything else is still a suggestion; decisions are in §6.

## 0. The short answers

**2FA.** The cause is found, and it is not IBKR's weekly rule, a competing login or an unclean shutdown.
The gateway's restart token is tied to the **network adapter the gateway sees when it starts**. This PC has
two: the Wi-Fi adapter and the **OpenVPN adapter**. When the VPN is on at login and off at the 05:45 restart
(or the other way round), IBKR rejects the token and asks for the YubiKey.

- Since Nov 23 there were 27 gateway restarts. **17 of 17 with the same adapter as the login were accepted.
  10 of 10 with a different adapter were rejected.** No exceptions (§2).
- Earlier retros blamed "the first restart after a full login". That pattern was real, but it was a side
  effect: after a reboot the gateway starts about 60 seconds **before** the VPN connects.

**Trades.** LIVE's last entry was DIA on Nov 5, and nothing has been missed since: from Dec 1 only one
instrument (DBC) reached the entry score, and the re-entry rule blocked it. The market is falling or flat
across most of the universe, and this is a long-only trend system, so it sits in T-bills. Up to November LIVE
filled at about the backtest's pace (8 fills in 4.5 months ≈ 21 a year, against ~20 expected).

Four things do make LIVE trade less than the design intends (§4):
1. **Only 2 of the 18 instruments can trade on LIVE right now.** 12 are behind the re-entry rule, and 6 are
   London-listed and still lack the UK trading permission.
2. 7 of those 12 locks come from signals LIVE **never actually bought**, and a lock never expires.
3. Orders are only placed after an AI news scan runs. On Dec 15 no scan ran, so no order could have gone out.
4. The dip-buy part of the strategy is off on LIVE (it needs USD 64k; LIVE has 36.6k). It is the only part
   that traded on PAPER in November.

Lowering the entry score just to see more trades is not supported by the evidence: the 4 blocked signals
since Dec 1 that have resolved would all have lost.

## 1. The 2FA record, Dec 5 → Dec 17

| # | Login (HKT) | Planned | What forced it | Gateway dark |
|---|---|---|---|---|
| 1 | Sun Dec 6 21:44 | yes | weekly touch. That morning's 05:45 restart had been rejected (VPN off from Sat 22:08), inside the weekend hold | weekend hold |
| 2 | Fri Dec 11 21:48 | no | the PC went down at 21:08 (unexpected shutdown, no blue-screen code) | 40 min |
| – | Fri Dec 11 22:00 | – | **the test restart I built on Dec 3 killed that working session**: the login was on Wi-Fi, the VPN connected 23 s later, the restart was rejected. Nobody touched again | **Fri 22:00 → Sun 21:35: the whole Friday US session** |
| 3 | Sun Dec 13 21:35 | yes | weekly touch (also covered a blue screen at 16:26 that day, code 0x1A / 0x1240 again) | – |
| 4 | Tue Dec 15 13:18 | no | **Windows Update restarted the PC at 06:17** (Insider build upgrade). Nothing ran until you signed in at 13:17 | 7.0 h |
| 5 | Tue Dec 15 13:31 | no | login #4 was on Wi-Fi, the VPN connected 43 s later, the 13:30 test restart was rejected | 1 min |
| 6 | Wed Dec 16 08:12 | no | the VPN went off at 14:38 on Dec 15 and stayed off overnight. The 05:45 restart was rejected | 2.4 h |
| 7 | Thu Dec 17 08:46 | no | the VPN went off at 22:32 on Dec 16. The 05:45 restart was rejected | 3.0 h |
| 8 | Thu Dec 17 ~09:0x | no | login #7 was on Wi-Fi, the VPN connected 14 s later, the 08:57 test restart was rejected. **A prompt was waiting as this was written** | ongoing |

- **8 logins in 12 days, 2 of them planned.**
- Of the 6 unplanned ones, **4 are the VPN/adapter mismatch** (#5-#8). The same mismatch caused the Dec 11
  dark session. The other 2 began with the PC restarting (#2 a crash, #4 Windows Update), and both were then
  followed by a mismatch.
- The quiet-window and replug rules from Dec 4 worked: there were no prompt storms, and each morning had
  one page and one prompt.

## 2. Root cause: the token is tied to a network adapter, and the VPN changes which one

**Evidence 1: the gateway's own log.** Every login and every accepted restart prints the adapter address
(MAC) that goes into the token:

```
login            Converting SOFT token to TST [..., prefix=77c3ae94|68:8F:C9:22:12:F3TST]   <- Wi-Fi adapter
accepted restart Converting TST token to SOFT [..., prefix=77c3ae94|00:FF:0F:2A:DD:62ST]    <- OpenVPN adapter
```

- `68-8F-C9-22-12-F3` is the USB Wi-Fi adapter ("Wi-Fi 4", AIC88DC).
- `00-FF-0F-2A-DD-62` is "TAP-Windows Adapter V9 for OpenVPN Connect". While the VPN is connected it has
  interface metric 1, so it outranks Wi-Fi.
- `88-AE-DD-41-09-57` (the Realtek wired port) appears once in November. Plugging in a cable would be a
  third identity.

**Evidence 2: every restart since Nov 23**, with the VPN state taken from Windows' network event log:

| Adapter at restart vs at login | Restarts | Accepted | Rejected |
|---|---|---|---|
| same | 17 | **17** | 0 |
| different | 10 | 0 | **10** |

The 10 rejections:

| Restart | Login was on | Restart was on | Why they differed |
|---|---|---|---|
| Nov 24 05:45 | Wi-Fi | VPN | VPN was off 21:17–22:59 on Nov 23; the login was at 21:20 |
| Dec 2 05:45 | Wi-Fi | VPN | reboot: gateway started 21:47:58, VPN connected 21:48:44 |
| Dec 4 05:45 | Wi-Fi | VPN | reboot on Dec 3: the same race |
| Dec 6 05:45 | VPN | Wi-Fi | VPN off Sat 22:08 → Sun 12:10 |
| Dec 11 22:00 | Wi-Fi | VPN | reboot: login 21:48:20, VPN 21:48:43 |
| Dec 15 13:30 | Wi-Fi | VPN | reboot: login 13:18:53, VPN 13:19:36 |
| Dec 16 05:45 | VPN | Wi-Fi | VPN off Dec 15 14:38 → Dec 16 08:11 |
| Dec 17 05:45 | VPN | Wi-Fi | VPN off Dec 16 22:32 → Dec 17 08:46 |
| Dec 17 08:57 | Wi-Fi | VPN | login 08:45:59, VPN 08:46:13 |
| (Nov 20 04:30) | – | – | before the network log starts (Nov 18); not checked |

**What this overturns in the earlier specs** (`IBKR_2FA_FLOOR_SPEC.md`):
- "The first restart after a full login is the risky one": a side effect of the reboot race. Dec 6, 16 and 17
  were second or third restarts and were rejected; the week of Dec 6–11 had 5 of 5 accepted because the VPN
  stayed on.
- H5 "an unclean shutdown voids the next token": not supported. Dec 17 had a tidy stop and was still
  rejected 11 minutes later.
- H1 "a competing IBKR Mobile login": not needed to explain anything since Nov 23. A dedicated IBKR username
  (old decision F5) is no longer worth doing for this reason.
- **R1, the test ("proving") restart, is now harmful.** It cannot fix a mismatch; it only triggers the
  rejection early. On Fri Dec 11 it ended a session that would have worked through the whole US session.

**Not proven yet:** exactly how the gateway picks the adapter (by the route to IBKR, or by adapter order).
That decides which permanent fix works, so it is test T1 in §5. Also unknown: whether IBKR additionally
minds the public IP changing between the VPN exit and Hong Kong. The fixes below keep both constant.

**Outside sources.** IBKR's own pages only describe the weekly rule: one manual login after the weekend
reset, with daily auto-restart in between, and "IBKR may also revoke the token in rare cases". No public
source I found names the adapter binding; other gateway projects report the same "asked again the day after
the weekly login" symptom and put it down to overnight disconnects.
- IBKR, Daily & Weekly Reauthentication: <https://www.interactivebrokers.com/docs/tws-api/doc/tws-settings/daily-weekly-reauthentication>
- IBC user guide: <https://github.com/IbcAlpha/IBC/blob/master/userguide.md>
- ibg-controller issue 93: <https://github.com/code-hustler-ft3d/ibg-controller/issues/93>
- QuantConnect IBAutomater issue 140: <https://github.com/QuantConnect/IBAutomater/issues/140>
- OpenVPN Connect service mode and command line: <https://openvpn.net/connect-docs/tutorials/windows-connect-service-daemon-mode.md>, <https://support.openvpn.com/hc/en-us/articles/41389237225499-OpenVPN-Connect-Workaround-for-CLI-Based-Connect-Disconnect-on-macOS-and-Windows>

## 3. The other causes still there

| Cause | Dec 5–17 | Note |
|---|---|---|
| PC went down unexpectedly | Dec 11 21:08 (no code), Dec 13 16:26 (blue screen 0x1A / 0x1240, the 5th with that code) | old decisions F1–F3 (crash dump, memory test, UPS) are still open |
| Windows Update restart | Dec 15 06:17, then 7 h with nobody signed in | the PC is on a Windows Insider build (26300), which restarts for upgrades often |
| Wi-Fi drops every day at 05:30 for about 1 min | every day | probably the router's nightly restart, 15 min before the 05:45 gateway restart. The VPN tunnel has survived it so far |
| The gateway needs a signed-in desktop | Dec 15 | a passkey prompt can't show before sign-in, so any reboot means waiting for you |

## 4. Why it trades so little

Sources: the LIVE and PAPER dashboard databases (`paper_trades`, `ib_mirror`, `board_scans`,
`board_scan_signals`, `rejected_signals`, `shadow_signals`), `dashboard/core/paper.py`, and the dashboard logs.
Read-only. A sub-agent gathered the counts; I checked the re-entry locks and the latest scan myself.

### 4.1 The record

Fills at the broker, per month (signals in the journal are in brackets):

| Month | LIVE | PAPER core strategy | PAPER dip-buy sleeve |
|---|---|---|---|
| Aug | 3 (34) | 4 (5) | – |
| Sep | 1 (69) | 2 (9) | – |
| Oct | 3 (5) | 1 (1) | 2 (2) |
| Nov | 1 (1) | 0 (0) | 10 (13) |
| Dec 1–17 | **0 (0)** | **0 (0)** | 0 (1) |

- LIVE's last fills: DIA Nov 5, DBC Oct 26, QQQ Oct 9, DIA Oct 1, QQQ Sep 4.
- PAPER's core strategy has not entered since EIMI on Oct 6. So this is the strategy, not LIVE alone.
- Now: LIVE holds no strategy position, 79.9% SGOV and 19.7% cash, NAV HKD 286,529.
- 85 LIVE signals in Aug–Oct never filled at the broker (ghost or unfunded orders, fixed in November).

### 4.2 Since Dec 1: what each scan found

| | LIVE | PAPER |
|---|---|---|
| Scans that could place orders | 20 | 29 |
| Signals at score 5 of 5 (the entry score) | 7, all DBC | 11, all DBC |
| ...blocked by the re-entry rule | 7 | 11 |
| Signals at 4 of 5, rejected as too weak | 30 (SHY 20, DBC 10) | 43 |
| Blocked by anything else (AI, long-only, caps, funding, permission, disconnect) | 0 | 0 |

- **The latest scan (Dec 16):** only SHY (short Treasuries) is a BUY, at 4 of 5. Gold, silver, world property
  and China are in downtrends; QQQ, DIA and copper score 2 of 5. A long-only trend system has nothing to buy.
- **Would the blocked signals have paid?** The shadow ledger tracks them: of 7 blocked SHY/DBC signals,
  4 have resolved and **all 4 lost** (−1R each); 3 are open.
- **Backtest expectation** (`HANDOFF.md`, `STRATEGY_IMPROVEMENT_SPEC.md`): about 40 trades a year without the
  re-entry rule, about 20 with it. Gaps between entries: median 1 week, 90th percentile 4 weeks, longest
  77 weeks. The current gap is 6 weeks: long, but inside what the rules produce.

### 4.3 What does hold LIVE back

**(a) Only SHY and VNQI can trade on LIVE today.**

| Group | Instruments | Count |
|---|---|---|
| Behind the re-entry rule, last loss really traded | DBC, DIA, IWM, QQQ, VNQ | 5 |
| Behind the re-entry rule, last "loss" **never bought on LIVE** | AMLP, ASHR, CPER, CSPX, CWB, EFA, EIMI | 7 |
| Not locked, but London-listed (no UK permission) | IGLN, ISLN, IDTM, IHYA | 4 |
| Not locked and tradable | SHY, VNQI | 2 |

- **The re-entry rule** (`paper.py:687`): after a loss on an instrument, no new long until the price is back
  above that losing entry plus 1R. It looks at the most recent closed journal row, funded or not, and it
  **never expires**. ASHR has been locked since Jul 17 on a signal LIVE never bought.
- The rule is backtested and deliberate: it halves the trade count (987 → 520) and cuts drawdown (−7.5% →
  −5.0%), at the cost of return (full-period CAGR 5.8% → 3.9%; out-of-sample 12.0% → 8.5%).
- **The UK permission** (Error 460, found Dec 1) is still not granted as far as the system can see. No
  London-listed instrument has ever filled on LIVE (CSPX 4 attempts, EIMI 7).

**(b) Orders wait for the AI news scan.** `place_from_state` runs only after a successful scan
(`service.py` ~2097), although the AI is "monitor only" and decides nothing. Scans fire on a score change or
after 8 idle hours. On Dec 15 LIVE skipped 26 scans ("headlines only") and ran no placement at all.

**(c) The dip-buy sleeve is off on LIVE.** It needs NAV ≥ USD 64k (`PHASE2_NAV_USD`); LIVE is at USD 36.6k.
Every PAPER fill since Oct 30 came from it (QQQ, XLK). Its results are not reviewed in this retro.

**(d) Gateway outages cost one US session** (Fri Dec 11, §1). No qualifying signal existed that day, so no
trade was lost, but it could have been.

**(e) One open bug on PAPER:** a SPY sleeve signal from Dec 14 is still unfunded, with
`qualify Stock(SPY) failed` logged 23 times. Cause not found yet.

### 4.4 What is not a cause

The AI gate (monitor-only on both), position caps, funding, the long-only guard and disconnects blocked
nothing since Dec 1. `MIN_STRENGTH` is 5 on both LIVE and PAPER; risk, caps and gates are otherwise the same.

## 5. Suggested spec

### Part A: 2FA down to the weekly touch

| # | Change | Who | Why |
|---|---|---|---|
| **A0** | **From today: keep the VPN connected all the time** (or off all the time). Don't plug in the network cable unless it stays in | you | Free, and it is what made Dec 6–11 a clean week |
| **A1** | **Adapter guard** in the login scripts and the watchdog: (1) record the adapter of every login from `launcher.log`; (2) after a reboot, wait up to 3 min for the VPN before starting the gateway; (3) when the adapter differs from the login's for 10+ min, send one push: "the VPN is off: tomorrow's 05:45 restart needs a touch unless it is back on" (not between 23:00 and 08:00); (4) write `adapter` and `adapter-mismatch` into the touch ledger | me | Removes the reboot race, and turns a silent overnight mismatch into a warning you can act on |
| **A2** | **Turn the test ("proving") restart off.** Keep the code; run it only on request | me | It cannot repair a mismatch, and on Dec 11 it cost a US session |
| **A3** | **Test T1, at the next touch that is needed anyway:** route IBKR's servers around the VPN (straight out over Wi-Fi), log in with the VPN on, and read which adapter the gateway reports | me + your touch | Tells us how the gateway picks the adapter |
| **A4** | **Permanent fix, depending on T1.** If it follows the route: keep IBKR traffic permanently off the VPN, so the gateway always sees Wi-Fi and the VPN can go on and off freely. If it follows adapter order: run the VPN as an always-on service that starts before sign-in, or pin the order | me (VPN settings: you) | Makes the gateway blind to the VPN |
| **A5** | **Stop surprise restarts:** leave the Windows Insider channel or pause its updates; finish old decisions F1–F3 (crash dump, memory test, UPS) | you | 2 of the 6 unplanned logins began with the PC restarting |
| **A6** | **Fallback if a month of A1–A5 is still not 1 a week:** a small dedicated PC for the gateway only: wired network, no VPN, release Windows, auto sign-in | you (hardware) | Takes the gateway off the gaming / VPN / Insider machine altogether |

Withdrawn from `IBKR_2FA_FLOOR_SPEC.md`: F5 (dedicated IBKR username) and the "first restart" theory.
Unchanged: the Sunday weekly touch, the quiet window, the replug rule.

**Acceptance:** 2 full weeks with only the Sunday touch, and no ledger line with `adapter-mismatch`.

### Part B: trading as much as the design intends

| # | Change | Who | Why |
|---|---|---|---|
| **B1** | **Grant the UK trading permission** (Client Portal → Settings → Trading Permissions → Stocks → United Kingdom) | you | Opens 6 of 18 instruments; 4 of them are not locked today |
| **B2** | **Place orders on every score change in the order window**, not only after an AI scan. PAPER first, then LIVE on your go-ahead | me | The AI decides nothing, yet a skipped scan day (Dec 15) is a day with no orders |
| **B3** | **Backtest two re-entry variants** on the current 18 instruments: (i) a lock expires after 8, 12 or 26 weeks; (ii) only losses the account really took create a lock. Report trades a year, return and drawdown, in and out of sample | me | 12 of 18 are locked, 7 on trades LIVE never made. No change before the numbers |
| **B4** | **Backtest entry score 4** on the current universe (no such study exists). Report the same figures | me | 30 LIVE signals were rejected at 4 since Dec 1; the recent ones lost, so this needs evidence either way |
| **B5** | **Review the dip-buy sleeve's PAPER results**, then decide whether LIVE gets it at a smaller size below USD 64k | me (review), you (decision) | It is the only part trading on PAPER |
| **B6** | **A weekly "why no trade" line** in the Monday report: per instrument, the score, the lock and how far the price is from releasing it, and permission | me | Silence then reads as a reason |
| **B7** | Fix the PAPER `qualify Stock(SPY) failed` bug | me | A funded signal is being dropped |

Not suggested: lowering the entry score or removing the re-entry rule without B3/B4. More trades is not the
goal; the backtests show these two rules trade return for a smaller drawdown, and that is a choice for you
to make with the numbers in hand.

**Acceptance:** every 5-of-5 signal on LIVE either fills or has a logged reason; B3/B4 reports delivered;
after B1, a London-listed instrument fills on LIVE.

## 6. Decisions for you

| # | Decision |
|---|---|
| D1 | Build A1 + A2 now (adapter guard; test restart off)? |
| D2 | What is the VPN for, and do you switch it off at night or does it drop by itself? That decides A4 |
| D3 | UK trading permission (B1): yours to do in Client Portal |
| D4 | Run the backtests B3 and B4? |
| D5 | Build B2 (orders no longer wait for the AI scan), PAPER first? |
| D6 | Leave the Windows Insider channel (A5)? |

## 7. One housekeeping item

While collecting the trade data, a sub-agent's command wrote the LIVE container's environment, API keys
included, into this session's tool-output folder:
`C:\Users\Cap\.claude\projects\D--quant\59173426-3950-457b-9088-ec9df0a66779\tool-results\b6js1s1xt.txt`.
It stayed on this PC and was not sent anywhere else by me. Delete it, or tell me to.

## 8. Implementation record: A1 + A2 (2026-12-17, ~21:30 HKT)

### 8.1 A finding that settles most of A3

`launcher.log` prints, at every gateway start, where the adapter comes from:

```
Connecting hdc1.ibllc.com:4001 (SSL) timeout=10000...
Updating machine info [connectionAddress=/10.8.0.6]...
MACNetworkInfo created <77c3ae94|00:FF:0F:2A:DD:62|10.8.0.6>.
```

`connectionAddress` is the local address of the gateway's own connection to IBKR's login server
(`Peer=hdc1.ibllc.com` in `jts.ini`), and the MAC is that adapter's. So **the adapter follows the route to
IBKR**, not the adapter order. 19 starts in the logs kept on this PC show it: `10.8.0.x` always comes with
the TAP adapter and `192.168.31.232` always with Wi-Fi. Windows gives the same answer without restarting
anything: `Find-NetRoute -RemoteIPAddress 103.38.91.3` returned the TAP adapter (`10.8.0.6`, route
`0.0.0.0/1`) at 21:25 with the VPN up, and the gateway's own 21:13 start reported the same.

What this means for A4: sending IBKR's servers straight out over Wi-Fi (a route around the VPN) should make
the gateway report Wi-Fi whether the VPN is on or off. That is still to be tested once (A3) before relying
on it; it has not been tried.

The lines also give the adapter at **rejected** restarts, so the ledger no longer has to infer it from VPN
events.

### 8.2 A2: the proving restart is off

- `ibkr-common.ps1`: new config key `provingRestart` (default `false`); `Test-ProvingEnabled`;
  `Request-ProvingRestart` arms nothing unless the key is true or it is called with `-Force`.
- `proving-restart.ps1`: a state armed while the switch is off is skipped before any `RESTART` is sent
  (this also covers an old process arming it). New `-Arm`: one proving restart on request.
- To switch it back on: `"provingRestart": true` in `C:\IBC-Live\weekly-touch.json`.

### 8.3 A1: the adapter guard

| Part | Where | What it does |
|---|---|---|
| Record | `ibkr-common.ps1` `Get-LauncherAdapterEvents`, `Update-AdapterState`; state in `C:\IBC-Live\Logs\adapter-guard.state.json` | Reads the adapter of every start, login and accepted restart from `launcher.log`. Keeps the adapter the current token is tied to, the one before, and the "usual" one (last accepted restart) |
| Ledger | `Update-TouchLedger` | `full-auth` lines carry `adapter`. `warm-restart` lines carry `adapter`, `loginAdapter` and `adapterMismatch` |
| Reboot race | `ibkr-live-autostart.ps1`, `Get-BootVpnWait` | Before launching the gateway it waits until the route to IBKR goes through the VPN: 180 s at most; 90 s if the usual adapter is not the VPN; 45 s if no VPN client is running. A toast says why. `bootVpnWaitSec: 0` turns it off |
| Warning | `watchdog.ps1`, `Get-AdapterGuardAction`, `Get-RouteAdapter` | About once a minute while the gateway is up, compares the adapter the route to IBKR uses now with the token's. After 10 min on another one: ledger line `adapter-mismatch` and ONE push. No push 23:00–08:00 (sent at 08:00 if it still differs), in the weekend hold, or within 3 h of the last one. `adapter-end` closes the incident |
| Login log | `ibkr-live-login.ps1` | Logs which adapter the login will be tied to |
| Monday report | `weekly-touch.ps1` | Adds "adapter (VPN) mismatch: N at a restart, M warned" |

Config keys (all in `weekly-touch.json`, defaults in `Get-WeeklyConfig`): `adapterWarnMin` 10,
`adapterQuietStart` 23:00, `adapterQuietEnd` 08:00, `bootVpnWaitSec` 180, `vpnAdapterPattern`,
`vpnClientPattern`.

### 8.4 Checks run

- `test-weekly2fa.ps1`: **100 pass, 0 fail** (84 before; new §8f has 16 checks). They include replays of
  Dec 16 (VPN off 22:32 → one push at 22:42), Dec 15 (reboot: the gateway waits for the VPN) and
  Dec 17 (both rejected restarts get `adapterMismatch: true` from the real log lines).
- Live, read-only: `Get-RouteAdapter` returned `VPN (00:FF:0F:2A:DD:62)`, the adapter the gateway itself
  reported at its 21:13 start.
- The watchdog was restarted through Task Scheduler at 21:29 (pid 16872 → 5428) and seeded the state from
  the dated launcher logs: token tied to Wi-Fi (Dec 17 08:45 login), usual adapter VPN.

- **A real login at 21:32** (the restarted watchdog raised a prompt and it was touched):
  - before launching, the login script logged "this login will be tied to VPN (00:FF:0F:2A:DD:62)";
  - the gateway then reported the same adapter (`MACNetworkInfo created <..|00:FF:0F:2A:DD:62|10.8.0.6>`);
  - the ledger line reads `"kind":"full-auth","hkt":"2026-12-17 21:32:33 HKT",...,"adapter":"VPN (00:FF:0F:2A:DD:62)"`;
  - the state file moved to the new token (VPN, 21:32:24);
  - no proving restart was armed (state still `done` from 08:57), so the session was not restarted before
    the 22:30 US open.

### 8.5 Not verified yet

- **The push itself.** No mismatch has happened since the build, and the gateway was down (waiting for a
  touch) the whole time. The decision logic is tested; the first real `adapter-mismatch` line will show it.
- **The boot wait on a real reboot.** Tested as a decision function only.
- **A watchdog-launched login in the first minute after sign-in** does not wait for the VPN; only the logon
  autostart does. If that case ever logs in on Wi-Fi, the 10-minute warning catches it.
- **The 05:30 Wi-Fi drop.** If the VPN has not reconnected by 05:45, the restart is rejected. The guard
  cannot prevent that; A4 (IBKR traffic off the VPN) does.
- **Night hours.** A VPN that goes off after 23:00 is recorded but not pushed until 08:00, which is after
  the 05:45 restart. That is the rule as specified; change `adapterQuietStart` if a late push is wanted.

Acceptance (unchanged): 2 full weeks with only the Sunday touch, and no `warm-restart` line with
`adapterMismatch: true`.

## 9. Backtests and the price-data check (2026-12-17, ~22:30 HKT)

User: "also backtest first for all potential signals or settings, show me results", then "Check live data".
Nothing in the trading rules or the databases was changed.

### 9.1 Backtests (B3, B4 and the other settings)

Run by a sub-agent with the existing harness (`dashboard/research/backtest.py`); 77 settings on three price
treatments. Tables: `tmp/backtest_2026-12-17/results.md` (not committed; `tmp/` is untracked).

- **The documented backtest returns were too high.** Yahoo's weekly bars for the London lines have wrong
  highs (CSPX: 87 of 105 weeks in 2024–25 with a high more than 6% above both open and close; QQQ: 0). The
  harness books a win when a high touches the target. Today's rules, 2016–2026: 8.5% a year as documented,
  6.8% with the highs repaired, 7.0% with US twins.
- **12 US-listed only** (what LIVE can trade now): 3.9% a year, drawdown −6.5%, 21 trades a year.
- **Re-entry rule off:** 9.7%, drawdown −6.2%, 59 trades a year. More exposure (62% against 41%), not better
  trades.
- **B3 (expiry 8/12/26 weeks, funded-only locks) and B4 (entry score 4):** not distinguishable from today's
  rules. The funding-order noise alone is 6.5–7.1%.
- **Position cap** 35%: 7.9%, drawdown −5.3%. 15%: 4.3%, −3.9%. Risk per trade above 1% changes little.
- Costs, FX and tax are not modelled; almost all the return is after 2016.

### 9.2 Does the live system use the faulty prices?

| Part | Data it reads | Affected? |
|---|---|---|
| Signals, entry score, stop and target distance, size | Yahoo weekly **closes** only (`providers.get_history`; ATR is close-to-close, `analyst/features.py`) | No. Weekly closes equal the last daily close in all 417 weeks checked, for all six London lines |
| Real positions (LIVE and PAPER) | The broker's own fills | No |
| Outcomes of never-funded signals, and the shadow ledger | Yahoo **daily highs and lows**, 1 year (`service.py:1239` → `paper._outcome_for`) | **Yes, for London lines** |
| Entry filter "objective edge" (`confidence_model`) | Built offline from Yahoo weekly highs and lows, all instruments pooled | Yes in principle (the bad highs make it more permissive); size not measured |
| Backtests | Yahoo weekly highs and lows | Yes (§9.1) |

What the outcome check found, against today's Yahoo bars:

- 53 wins and losses in the two databases were decided from daily bars. 48 match. **5 do not, all CSPX or
  EIMI, all losses, all never-funded signals.**

| Row | Recorded | Today's bars say |
|---|---|---|
| LIVE #61 CSPX | LOSS 2026-08-25 at 813.20 | Low that day 824.50. The stop was never reached before the horizon (lowest close 818.15) |
| LIVE #62 EIMI | LOSS 2026-08-26 at 52.57 | Low that day 55.13. Never reached before the horizon |
| LIVE #140 CSPX | LOSS 2026-10-07 at 830.78 | Low that day 837.71. First reached 2026-10-15 |
| PAPER #159 CSPX | LOSS 2026-09-23 at 822.98 | Low that day 829.90. First reached 2026-10-01 |
| PAPER #161 EIMI | LOSS 2026-09-30 at 53.86 | Low that day 54.69. First reached 2026-10-13 |

- **Why (partly proven):** the PAPER log shows #159 and #161 were resolved at 06:50 and 06:58 UTC, before the
  London market opened (07:00 UTC in summer time), on a bar labelled that same day. So Yahoo was serving a
  bar for the day before any trade, with a low at or below the stop; it has since been corrected. I have
  not seen such a bar myself. For US tickers Yahoo served no bar before the open (checked 14:16 UTC today).
  The LIVE log does not go back far enough to time #61, #62 and #140.
- **Effect:** these rows feed the re-entry rule. LIVE #61 and #62 locked CSPX and EIMI from late August for
  losses that never happened. The locks in force today rest on later rows that are real losses (#140 by
  Oct 15, EIMI #105 on Sep 14), so today's lock list does not change. No real money was involved: LIVE has
  never filled a London line.
- **Not seen but possible:** a false win from a bad high. CSPX has 48 daily highs in the last year more than
  3% above the bar's open and close, EIMI 13. No London row is recorded as a win.

### 9.3 Suggested (not built)

| # | Change | Why |
|---|---|---|
| C1 **(built, on PAPER; §9.4)** | Resolve never-funded and shadow outcomes only on **completed** daily bars, and reject a bar whose high or low is far outside its own open/close and its neighbours | Removes the pre-open bar and the bad highs from the journal |
| C2 | Correct the 5 rows above (2 become "expired", 3 keep the loss with the real date) | The re-entry rule and the journal read them |
| C3 | Repair or replace the London highs and lows in the backtest harness, and rebuild `confidence_model` on the repaired data | The documented returns and the edge filter rest on them |
| C4 | Capture Yahoo's London bars once before the open (about 15:45 HKT) | Direct evidence for the cause |

### 9.4 C1 built and on PAPER (2026-12-17, 22:43 HKT). LIVE unchanged

User: "Fix on PAPER".

- **Code:** `dashboard/data/providers.py`: `day_close_utc`, `sane_daily_bars`, `get_resolution_ohlc`.
  `dashboard/web/service.py`: both resolver calls (`paper.resolve_open`, `shadow.resolve_open`) now take
  `get_resolution_ohlc`.
- **Switch:** `RESOLVE_SANE_BARS=1`, set in `docker-compose.yml` (PAPER) only. Unset means the old behaviour,
  so LIVE is unchanged even if it is rebuilt from this tree.
- **Rule 1, completed days only:** a daily bar is used once its exchange has closed, plus 30 minutes
  (London 16:30 local, New York 16:00 local). Cost: a never-funded signal's outcome is recorded up to one
  day later. Funded trades still close on the broker's fill.
- **Rule 2, implausible highs and lows:** a high or low more than max(3%, 6 x the median daily move of the
  previous 60 bars) outside the bar's own open and close is pulled back to the open/close range. So is a
  high below, or a low above, that range, and a zero. Opens and closes are never changed.
- **Tests:** `dashboard/tests/test_resolution_bars.py`, 37 checks, all pass, including a replay of PAPER #159
  (phantom stop at 06:50 UTC is no longer taken) and of a CSPX bar with a false 800.00 high (no false win;
  the real low still stops a trade). `test_paper` 76, `test_fidelity` 27, `test_service`, `test_ledger`,
  `test_ib_exec`: pass.
- **Deploy:** PAPER dashboard only (`docker compose build dashboard`, `up -d --no-deps dashboard` in
  `/home/cap/quant`); the paper gateway was not restarted. The build took 16 minutes because the
  dependency layer was rebuilt. All 154 `.py` files in the container match the repo; the page answers; no
  tracebacks.
- **Checked in the running container** (14:45 UTC, both markets open): the flag reads on; today's bar is
  dropped for all 18 instruments; bars changed in one year: CSPX 48 highs and 1 low, EIMI 13 highs, IGLN 2,
  ISLN 2, IDTM 2, IHYA 2; **all 12 US lines 0**.
- **Not verified:** a real pre-open phantom bar being ignored (next London pre-open is about 15:00–16:00
  HKT). On 2026-03-02 several London bars have an open outside the high-low range; the rule trusts the open
  there (differences under 0.5%).
- **Seen, not caused by this change as far as I can tell:** the PAPER container prints IBKR error 162 for
  USDHKD history ("Trading TWS session is connected from a different IP address"). It is not written to
  `dashboard.log`, so I cannot tell when it started.
- **Still open:** C2 (correct the 5 rows), C3 (backtest data and `confidence_model`), C4 (capture the
  pre-open bar), and LIVE.
