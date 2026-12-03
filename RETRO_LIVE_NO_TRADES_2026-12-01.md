# Retro: LIVE "no trades" + idle cash (2026-12-01)

Asked: "Check if quant live is running fine, I found no trades yet which is weird, retro". All times
HKT unless marked. Account U12991898 (LIVE).

## Verdict

| | Status |
|---|---|
| LIVE dashboard running, connected, reconciled | ✅ healthy. `/status ok=true`, NAV HKD 286,330, DD −0.83%, 0 open positions, reconcile matches |
| Weekend display mode (first run) | ✅ API off Sat 17:37 → Sun 20:00. PAPER reconnected 20:05, LIVE reconnected 20:40 (after the 20:35 weekly login) |
| No new strategy trades | ✅ **expected.** The rules are holding, not failing (§1) |
| Cash shield | ❌ **broken since Fri Nov 27.** SGOV was sold and IB01 was never bought: **100% cash, earning nothing** (§2) |
| Gateway link | ⚠️ 11× IBKR connectivity loss (Error 1100) on Mon 16:23–17:00 and Tue 20:00–21:00. Each recovered on its own (§3) |

## 1. Why there were no trades: the rules working as designed

Last LIVE entry: DIA on Nov 5. There were 25 board scans since Nov 20, and the latest (Dec 1 16:23 UTC) reads:

| Instrument | det. strength | LLM | Why no order |
|---|---|---|---|
| DBC | **5** BUY | BUY 0.86 | **Re-entry gate.** It's 29.93, and needs to reclaim 34.64 (Oct 26 loss entry 33.68 + 1R). This is the same block found Nov 26 |
| SHY | 4 | BUY 0.82 | below MIN_STRENGTH 5 |
| CSPX | 4 | WAIT | below 5 |
| IGLN / ISLN / VNQI / ASHR | 3 | SELL/WAIT | below 5, and long-only (no shorts) |
| CPER / QQQ | 2 | WAIT | below 5 |

- **Matches the backtest.** The Nov 26 backtest of the exact LIVE plan has the same last entry (DBC Oct 26). The
  OOS drought statistics are median gap 1 wk, p90 4 wk, max 77 wk, and 27% of weeks are ≥4 wk since the last
  entry. The current ~4-week gap is normal.
- **Visibility gap (minor).** A re-entry-gate block is not written to `rejected_signals` (there have been 0 rows
  since Nov 20). The only trace of why DBC is skipped is the gate panel. That makes "no trades" look like
  "nothing happening".

## 2. The real problem: IB01 orders rejected, Error 460 "No trading permissions"

Timeline:
- **Wed Nov 26:** LIVE switched to `CASH_SHIELD_SYMBOL=IB01` (user-approved). The migration plan is to sell SGOV
  in US hours, then buy IB01 in LSE hours.
- **Fri Nov 27 15:00 UTC:** SELL 291 SGOV **filled** (`order_exec_log`). Proceeds went to cash.
- **Fri Nov 27 → Tue Dec 1:** every IB01 BUY (238–239 sh, MKT, DAY) was **cancelled by IBKR within <1 s**, with
  `Error 460: No trading permissions`. That's 11 attempts so far.
  - The cash-sweep raised 8 red events and critical Telegram pushes ("IB01: cash shield NOT executing").
  - It keeps retrying every cycle.
- **Result:** the account is all cash (TotalCash HKD 286,388 ≈ USD 36.8k). At a ~4% T-bill yield that's
  ≈ USD 4/day forgone, ≈ USD 20 so far. The cost is small, but it never fixes itself.

**Root cause:** U12991898 has no trading permission for UK/LSE-listed ETFs. PAPER accounts carry broad permissions,
so PAPER's clean SGOV → IB01 migration on Nov 23 could not catch this. The Nov 26 HANDOFF named exactly this risk:
"if permission is missing, a RED alert appears; the fallback is to remove the env line and redeploy". The alerts
fired, but nothing acted on them.

**Fix: one of these (the user's choice):**
- **A. Grant the permission.** In IBKR Client Portal → Settings → Account Settings → Trading Permissions, add
  Stocks for **United Kingdom** (the LSEETF venue). This keeps IB01's advantage (no 30% US withholding on
  distributions). Approval can take ~1 business day, and the sweep buys IB01 on its next LSE-hours cycle after
  that, with no deploy.
- **B. Revert to SGOV.** Remove `- CASH_SHIELD_SYMBOL=IB01` from `docker-compose.live.yml` and redeploy LIVE (no
  gateway touch). The sweep re-parks cash in SGOV in the next US session. This loses the withholding advantage.

### Update 2026-12-02/03: reverted to SGOV, and the same permission blocks 6 core instruments

**Revert done.** User: "Revert LIVE to SGOV".
- `CASH_SHIELD_SYMBOL=IB01` was removed from `docker-compose.live.yml`.
- **LIVE redeploy:** OK Wed 2 Dec 06:15 HKT, gateway untouched. The container env no longer sets the variable,
  so the shield is the default SGOV, and `/status` reports shield SGOV.
- **The first attempt failed:** WSL's `/mnt/d` mount had gone stale ("No such device"). It was remounted as root
  (`umount -l /mnt/d; mount -t drvfs D: /mnt/d`). **Note:** the weekend cron also runs from `/mnt/d`, so a stale
  mount silently stops it.
- **SGOV not bought yet (Thu 3 Dec 21:5x).** The box was down from Wed 21:07 to Thu 21:49 (see
  `RETRO_2FA_2026-12-03`), so there has been no US session since the revert. Expect the buy at the Thu 22:30 US
  open.

**More permissions are needed: the core universe has the same gap.** The universe has 6 instruments that
route to LSEETF:
- IGLN, ISLN (metals);
- CSPX (S&P 500 UCITS);
- IDTM (7–10y Treasuries);
- IHYA (high yield);
- EIMI (EM).

LIVE has **never filled one of them**:

| Instrument | LIVE entries since Aug 20 | Outcome |
|---|---|---|
| CSPX | #57, #59, #61, #140 | 2× "entry never filled at the broker ... broker-side rejection", 2× "signal only, never funded" |
| EIMI | #58, #60, #62, #98, #100, #103, #105 | 5× never filled ("ghost, auto-cancelled", perm_id 0), 2× signal only |
| IGLN / ISLN / IDTM / IHYA | none reached 5/5 on LIVE | would fail the same way |

- perm_id 0 means IBKR never accepted the order. That is the same signature as the IB01 Error 460 rejections, on
  the same LSEETF venue.
- **Consequence:** about a third of the strategy's universe can't trade on LIVE. The backtest assumes all 18
  can, so it overstates LIVE.
- **Fix (user, IBKR Client Portal):** Settings → Account Settings → Trading Permissions → Stocks → add **United
  Kingdom**. This one permission covers all 6 instruments, and IB01 too, if you later want it back.
- US-listed ETFs are fine: SGOV, DIA, DBC, EFA and CWB have all filled on LIVE.

## 3. Gateway connectivity blips

- **What happened:** Error 1100 "Connectivity between IBKR and Trader Workstation has been lost" ×11, in two
  bursts:
  - Mon Nov 30 ~16:23–17:00;
  - Tue Dec 1 ~20:00–21:00.
- **Consequence:** in-flight requests timed out. All 13 "executor closure sync error" tracebacks are
  `TimeoutError`s from `sync_closures()` during these bursts, plus "Peer closed connection" / "Socket disconnect".
- **Recovery:** each time, the session came back by itself ("restored - data maintained"), the dashboard
  reconnected, and the reconcile matched. No position was at risk (0 open), and the scoring kept running from
  yfinance.
- **Unexplained:** these are IBKR ↔ gateway drops, on the internet/IBKR side, not dashboard bugs. The cause
  isn't known. Watch whether they recur at the same hours.

## 4. Follow-ups

1. **Now:** decide A or B in §2 (user).
2. **Small fixes:**
   - Write re-entry-gate blocks to `rejected_signals`, so the Signals & Gates / retro view shows why a 5/5 signal
     was skipped.
   - Log `sync_closures` timeouts as one WARNING line, not a full traceback.
   - Stop the IB01 alert after the first Error 460: it's a permission problem, so retrying doesn't help.
3. **Process lesson:** a venue or permission change can't be validated on PAPER alone. Before switching LIVE to
   a new exchange, confirm the LIVE account's trading permissions for it (or place one tiny test order).
