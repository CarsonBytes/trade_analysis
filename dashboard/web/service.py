"""Service layer: holds the live in-memory state and the refresh functions.

Two refresh tiers (this is the whole budget strategy):
  - refresh_cheap(): prices + deterministic scores for ALL instruments. No LLM,
    so it can run as often as the UI asks (every minute is fine).
  - refresh_llm():   one batched board-scan call. Throttled + budget-guarded.
"""
from __future__ import annotations

from dashboard.core import net  # noqa: F401

import datetime as dt
from concurrent.futures import ThreadPoolExecutor

from analyst.features import compute_facts  # quant/
from analyst import usage_log
from dashboard.instruments import active_universe, active_by_key
from dashboard.data.providers import get_history
from dashboard.core.scoring import score_from_facts, rank, Score
from dashboard.web.news_sources import fetch_headlines
from dashboard.web.board_scan import run_board_scan, InstrumentSignal, BoardScan
from dashboard.web import board_scan
from dashboard.core import shared_cache
from dashboard.data.providers import get_ohlc
from dashboard.data.providers import get_resolution_ohlc
from dashboard.core import store
from dashboard.core import paper
from dashboard.core import journal
from dashboard.core import notable_events
from dashboard.core import sleeve
from dashboard.execution import executor
from dashboard.execution import broker          # BROKER-aware dispatch (mt5 executor | ib_exec)
from dashboard.data import mt5_client
from dashboard.core.log import log

# ---- live state (single process, so plain dict is fine) --------------------
STATE: dict = {
    "scores": {},          # key -> Score
    "live": {},            # key -> {price, src, spread}  near-tick when MT5 present
    "spark": {},           # key -> list[float]  short recent close series for mini-charts
    "positions": {},       # paper_id -> live MT5 position (real fill + P&L)
    "llm": {},             # key -> InstrumentSignal
    "macro_note": "",
    "news": [],            # list[str]
    "sources": {},         # key -> provider label
    "last_cheap": None,    # datetime
    "last_llm": None,      # datetime
    "last_status": "not run yet",
    "mt5_available": False,
    "conn": None,          # MT5 connection quality: {server, ping_ms, connected, ...}
    "calls_today": 0,
    "cap": 200,
    "shared_calls_today": 0,       # cross-project (quant+study+events) usage of the shared key
    "shared_calls_by_project": {},
    "pnl_crosscheck": {},          # Layer 2 (2026-07-27): equity-route vs trade-route P&L
                                   # agreement -- see pnl_crosscheck()
}


RECONCILE_PERIODIC_SEC = 600   # 2026-07-21: broker reconciliation (STATE["reconcile"], the
                                # System Health banner's "reconcile:" line) used to run ONLY
                                # on a fresh IB connection -- fine for CATCHING a mismatch
                                # quickly (a fresh connect is exactly when one is likely), but
                                # nothing ever re-ran it on a long-lived connection, so a
                                # since-fixed mismatch could show "mismatch found" forever,
                                # surviving any number of browser refreshes. 10min keeps the
                                # banner honestly current without adding meaningful IB API
                                # load (a plain positions/open-orders diff, not a data fetch).


def reconcile_due(last_ts: dt.datetime | None, now: dt.datetime,
                  periodic_sec: float = RECONCILE_PERIODIC_SEC) -> bool:
    """Should broker reconciliation run now, independent of the fresh-connection trigger
    (checked separately via ib_client.reconcile_needed())? True if it's never run yet, or
    periodic_sec has elapsed since the last run."""
    if last_ts is None:
        return True
    return (now - last_ts).total_seconds() >= periodic_sec


def _now() -> dt.datetime:
    return dt.datetime.now()


def _calibrate_mt5_offset() -> float:
    """MT5 stamps ticks in the broker's SERVER timezone. raw age = now - server
    stamp = real_age - offset, where offset = server lead over UTC (e.g. +3h for
    a UTC+3 broker). A truly fresh tick has real_age ~ 0, so its raw age ~ -offset
    -- i.e. NEGATIVE for a broker ahead of UTC. So we estimate the offset as
    -(most-negative raw age), rounded to 30 min. This handles brokers ahead of
    UTC (the previous version only handled brokers behind, and silently left
    offset=0 -- which fed pre-entry ticks into trade resolution)."""
    raw = [v.get("age") for v in STATE["live"].values()
           if v.get("src") == "mt5-tick" and v.get("age") is not None]
    # the freshest tick has the most-negative raw age; -that ~= the server lead
    cand = -min(raw) if raw else None
    prev, _ = store.cache_get("mt5_offset_sec")
    prev = prev if isinstance(prev, (int, float)) else None
    if cand is not None and -7200 <= cand <= 50400:  # plausible: -2h .. +14h
        off = round(cand / 1800) * 1800
        store.cache_set("mt5_offset_sec", off)
    else:
        off = prev or 0.0
    STATE["mt5_offset_sec"] = off
    # apply correction so 'age' shows true freshness; keep raw for the log
    for v in STATE["live"].values():
        if v.get("src") == "mt5-tick" and v.get("age") is not None:
            v["raw_age"] = v["age"]
            v["age"] = max(0.0, v["age"] + off)  # real_age = raw_age + offset
    return off


def _score_one(inst):
    series, source = get_history(inst)
    if series is None:
        return inst.key, None, source, None, None, None, None, None
    # F1 (IBKR_STRATEGY_FIDELITY_SPEC, 2026-11-21): SCORE on completed weekly bars only -- the
    # same bars the backtest scored. The untrimmed `series` still supplies the live price and
    # the sparkline below (its last bar is the current, in-progress week).
    from dashboard.data.providers import scoring_series
    scored = scoring_series(inst, series)
    if scored is None or len(scored) < 2:
        return inst.key, None, source, None, None, None, None, None
    facts, text = compute_facts(scored, inst.key)
    # which completed weekly bar produced this signal -- paper.place_from_state() allows ONE
    # funded entry per instrument per signal bar, like the backtest (one trade per setup)
    facts["signal_bar"] = str(scored.index[-1])[:10]
    score = score_from_facts(inst.key, facts, text)
    # short recent close series for the per-card sparkline (last ~72 bars,
    # rounded + as a plain list to keep the page payload small)
    spark = [round(float(x), 6) for x in series.tail(72)]
    # near-tick live price from MT5 if available, else last bar close (no extra fetch)
    tick = mt5_client.get_tick(inst.mt5)
    if tick is not None:
        live_px, live_src, spread, age = tick["mid"], "mt5-tick", tick["spread"], tick["age_sec"]
    else:
        live_px, live_src, spread, age = float(series.iloc[-1]), source, None, None
    return inst.key, score, source, live_px, live_src, spread, age, spark


UNTRACKED_DAY_OPEN_KEY = "untracked_day_open"


def untracked_day_change(rows: list[dict], day_open: dict | None, today: str,
                         usd_to_base: float, base_ccy: str) -> tuple[float, dict]:
    """PURE (G6.2, 2026-11-23): today's P&L (base ccy) of positions the strategy doesn't own,
    priced against the day-open marks. -> (pnl, day_open_to_store). The first call on a new
    day records the open marks (pnl 0); symbols that appear later in the day are added at
    their first mark. A symbol closed during the day drops out (its move stays in the
    'FX & other' residual)."""
    snap = dict(day_open or {})
    if snap.get("date") != today:
        snap = {"date": today, "marks": {}}
    marks = dict(snap.get("marks") or {})
    pnl = 0.0
    for r in rows or []:
        sym, qty, px = r.get("symbol"), float(r.get("qty") or 0.0), r.get("market_price")
        if not sym or px is None or not qty:
            continue
        if sym not in marks:
            marks[sym] = [qty, float(px)]
            continue
        open_qty, open_px = marks[sym]
        q = qty if abs(qty - float(open_qty)) < 1e-9 else min(qty, float(open_qty), key=abs)
        move = q * (float(px) - float(open_px))
        pnl += move if (r.get("currency") or "USD") == base_ccy else move * usd_to_base
    snap["marks"] = marks
    return pnl, snap


def untracked_day_pnl(rows: list[dict], today: str, usd_to_base: float, base_ccy: str) -> float:
    """untracked_day_change() with the day-open snapshot persisted in the cache. Never raises."""
    try:
        snap, _ts = store.cache_get(UNTRACKED_DAY_OPEN_KEY)
        pnl, new_snap = untracked_day_change(rows, snap, today, usd_to_base, base_ccy)
        if new_snap != snap:
            store.cache_set(UNTRACKED_DAY_OPEN_KEY, new_snap)
        return pnl
    except Exception as e:                             # noqa: BLE001
        log.debug("untracked day pnl failed: %s", e)
        return 0.0


# ---- pure sanity-guard logic (no I/O -- unit-testable in isolation) --------------------
def is_nl_implausible(new_nl: float, prev_nl: float | None, lo: float = 0.5, hi: float = 2.0) -> bool:
    """Does a new NetLiquidation reading look wrong relative to the last known-good value?
    False if there's no real baseline yet (prev_nl is None/<=0 -- nothing to compare against,
    so the first-ever reading is always accepted). True if the new value hits zero/negative,
    or moves outside a [lo, hi] x prev_nl band (default: outside 0.5x-2x)."""
    if prev_nl is None or prev_nl <= 0:
        return False
    if new_nl <= 0:
        return True
    return not (lo <= (new_nl / prev_nl) <= hi)


def pending_confirms(pending_val: float | None, new_val: float, tol: float = 0.01) -> bool:
    """Does new_val match a previously-held pending anomaly (within tol)? Explicit
    'is not None' rather than truthiness -- pending_val==0.0 is a legitimate (if rare) value
    to confirm, and treating it as falsy would leave a genuine confirmed drop-to-zero stuck in
    pending limbo forever."""
    return pending_val is not None and abs(pending_val - new_val) < tol


def is_equity_jump_implausible(new_val: float, prev_val: float, gpv: float | None) -> bool:
    """Does a new equity_history reading look like an unexplained jump (a deposit/withdrawal,
    or corrupted data) rather than ordinary trading movement -- i.e. should it be held for
    confirmation before being recorded, and logged as a cash flow (not P&L) once confirmed?

    FOUND 2026-07-10: the original fixed 0.5x-2.0x band only ever caught LARGE jumps -- it
    correctly flagged a ~10x deposit, but would silently miss a routine ~30% monthly
    contribution (the user's actual funding plan) once the account is big enough that the
    contribution is a smaller fraction of NAV, letting it get counted as fake trading P&L.

    Fix: when there are NO open positions (gpv <= ~0), NOTHING legitimate should move
    NetLiquidation beyond tiny interest/FX noise -- so ANY change past a small noise band is
    flagged, catching deposits/withdrawals of any size. With open positions, mark-to-market
    P&L can legitimately swing equity a lot, so fall back to the wider ratio band (a tight
    absolute band would misfire constantly on ordinary position price moves)."""
    if prev_val <= 0:
        return False
    if new_val <= 0:
        return True
    no_positions = gpv is not None and gpv <= 1.0
    if no_positions:
        noise_band = max(100.0, prev_val * 0.005)   # generous vs typical interest/FX noise
        return abs(new_val - prev_val) > noise_band
    return not (0.5 <= new_val / prev_val <= 2.0)


# ---- external cash-flow detection (deposits/withdrawals) -------------------
# ADDED 2026-07-27, after a real HKD 30,000 monthly deposit landed on the LIVE account
# while 9 ETF positions were open and was counted as trading profit (P&L displayed 32,071
# HKD vs a true 2,066 -- a 15x overstatement). is_equity_jump_implausible() above only
# tightens its band when the account is FLAT; with positions open it falls back to the wide
# 0.5x-2.0x ratio band, and 132102/102120 = 1.29 sails straight through. Magnitude alone
# CANNOT work here -- with positions open, a 29% deposit and a 29% market move are
# indistinguishable by size.
#
# Structural signature (REVISED 2026-09-30, see the incident note in the function):
# NetLiq = cash + position_value_signed, so the position term cancels out of
# (d_NL - d_cash):
#
#   event         | d_nl | d_cash | discriminator
#   --------------|------|--------|-------------------------------------------------
#   deposit       | +X   | +X     | positions unchanged: d_nl == d_cash
#   withdrawal    | -X   | -X     | ...and the cash delta IS the outside money
#   buy/sell fill | ~0   | -/+X   | equity didn't move: money moved cash <-> positions
#   market move   | +/-P | ~0     | cash untouched: that IS trading P&L
#
# Cash must move materially (rules out market moves), and the move must not be explained
# by positions absorbing it (rules out our own fills). Size-independent -- catches a 3k
# deposit as reliably as a 30k one.
CASH_FLOW_MIN_ABS = 1000.0    # floor: below this it's dividends/interest/commission noise,
CASH_FLOW_MIN_PCT = 0.005     # ...or 0.5% of NetLiq, whichever is LARGER. Deliberately set
                              # above a plausible quarterly dividend credit (~500 HKD on a
                              # ~100k book): a dividend is genuine strategy return and must
                              # stay in P&L, NOT be netted out as if it were a deposit.
                              # Layer 2 (broker P&L cross-check) catches whatever slips past.


def hist_cash_gpv(entry) -> tuple[float | None, float | None]:
    """(cash, gpv) from an equity_history entry. Returns (None, None) for the legacy
    3-field [ts, netliq, ccy] entries written before 2026-07-27 -- callers must treat that
    as "can't run the structural check here" and fall back to the magnitude heuristic,
    NOT as "cash was zero"."""
    if len(entry) >= 5 and entry[3] is not None and entry[4] is not None:
        return float(entry[3]), float(entry[4])
    return None, None


def detect_external_cash_flow(prev_nl, prev_cash, new_nl, new_cash, netliq,
                              tol: float | None = None) -> float | None:
    """The signed external flow (+deposit / -withdrawal) between two account snapshots, or
    None if this looks like ordinary trading/market movement. See the case table above.

    REVISED 2026-09-30 -- never looks at GPV. The original version used
    `d_cash + d_gpv` on the identity "NetLiq = cash + GPV", but IBKR's
    GrossPositionValue is the sum of ABSOLUTE values, so that identity only holds when
    there are no shorts. The unintended HYD/CWB shorts were covered on 2026-09-29 and
    every short-covering window computed `d_cash + d_gpv` as a large NEGATIVE residual
    (abs-GPV shrank together with cash), booking three phantom withdrawals totalling
    -4,872,560.77 HKD: the portfolio card read "up HKD 4,955,669 (-129.30%)", the
    deposit-adjusted equity chart jumped ~4.87M, and Layer 2 raised a DIVERGED alert
    (gap 4.96M vs tolerance 56k -- correctly, it was the canary). Shorts-proof now: the
    position term cancels out of (d_NL - d_cash) whether it is long or short.

    Returns the CASH delta (not the NetLiq delta) when positions didn't move, so the
    amount excludes market drift on open positions -- verified on the 2026-07-27 deposit:
    cash-derived gives exactly 30,000.00, while the NetLiq delta gives 29,981.95 (the
    -18.05 is real position drift over the 10-min snapshot window, which belongs in P&L,
    not folded into the deposit)."""
    if None in (prev_nl, prev_cash, new_nl, new_cash):
        return None                       # legacy entry / broker didn't report the fields
    if tol is None:
        tol = max(CASH_FLOW_MIN_ABS, abs(netliq or 0.0) * CASH_FLOW_MIN_PCT)
    d_nl = new_nl - prev_nl
    d_cash = new_cash - prev_cash
    if abs(d_cash) <= tol:
        return None                       # cash untouched: market-only move
    if abs(d_nl - d_cash) <= tol:
        return d_cash                     # positions unchanged: the cash delta IS the
                                          # outside money (deposit/withdrawal)
    if abs(d_nl) <= tol:
        return None                       # equity unchanged: cash merely moved into/out
                                          # of positions (a fill, not outside money)
    return d_nl                           # mixed window (flow + fill together): the
                                          # equity delta is the best available estimate


# ---- Layer 2: independent P&L cross-check ---------------------------------
# ADDED 2026-07-27 alongside detect_external_cash_flow(). Layer 1 is still a heuristic on
# broker-reported balances; this is a genuinely INDEPENDENT second opinion, reached by a
# different route entirely, so a misbooked cash flow can't hide in both at once.
#
#   equity route (what the dashboard shows) : deposit-adjusted NetLiq change since tracking
#   trade route  (rebuilt from the journal)  : sum(closed trades' realized $) + broker unrealized
#
# These should agree to within cash interest + dividends + FX drift. A deposit wrongly booked
# as profit inflates ONLY the equity route -- on 2026-07-27 that was a 30,000 HKD gap on a
#   132k account (23%), which this would have surfaced within one tick.
PNL_CROSSCHECK_MIN_ABS = 5000.0    # base-ccy floor; below this the gap is ordinary
PNL_CROSSCHECK_MIN_PCT = 0.05      # interest/dividend/FX accumulation, not a misbooking

# --- equity / SGOV history sampling (2026-10-03) --------------------------------
# 2026-09-26 (2aabd62) switched both series from a ~10min throttle to "one point per UTC
# day" so the 3000-point budget would cover years instead of ~21 days. The long-history
# goal was right; the cost was that EVERY consumer of these series became day-granular:
#   * the "P&L over time" chart at period 1W drew 7 points, each up to 24h stale, so a
#     week's intraday swings (measured live: ~830 HKD peak-to-trough inside one 7d
#     window) were invisible and even the window's endpoints lagged the real equity;
#   * drawdown-from-peak, its duration badge, and pnl_crosscheck()'s equity route all
#     inherited the same daily sampling.
# Fixed by keeping BOTH properties: sample every ~10min as documented, and when the
# budget is exceeded, halve the resolution of everything older than the recent tail
# instead of discarding it. The newest EQUITY_TAIL_KEEP points therefore always keep
# full cadence (the 1W/1M charts are exact), while older history degrades gracefully
# to 20/40/80-minute spacing and still spans months.
EQUITY_SNAPSHOT_MIN_SEC = 600
EQUITY_HISTORY_MAX = 3000
EQUITY_TAIL_KEEP = 1440          # newest 10 days stay at full ~10min resolution


def _thin_history(hist: list, cap: int = EQUITY_HISTORY_MAX,
                  tail: int = EQUITY_TAIL_KEEP) -> list:
    """Progressively decimate a history series to fit `cap`: the newest `tail` rows are
    kept verbatim, the older prefix is halved (every 2nd row). Pure, no I/O -- unit-tested.
    Halving rather than truncating is what keeps long history AND recent resolution; the
    next time the cap is hit the prefix halves again, so resolution degrades geometrically
    backwards in time instead of the old data simply disappearing."""
    if len(hist) <= cap:
        return hist
    if tail <= 0:                       # defensive: never drop the whole series
        return hist[-cap:]
    head, tail_rows = hist[:-tail], hist[-tail:]
    return (head[::2] + tail_rows)[-cap:]


def _should_snapshot(last_ts, now_s, min_sec: int = EQUITY_SNAPSHOT_MIN_SEC) -> bool:
    """Is a new equity/sgov history point due? Extracted so the cadence rule is testable
    on its own.

    This WAS `_last_date != _today` (2aabd62) -- one point per UTC day -- which made every
    downstream chart/crosscheck day-granular (see the block above). A plain elapsed-time
    throttle is the rule the surrounding comment has always claimed, and it is what makes
    a 1W chart show the week rather than seven day-old samples."""
    return last_ts is None or (now_s - last_ts) >= min_sec


def pnl_crosscheck() -> dict:
    """{"ok", "gap", "equity_pl", "trade_pl", "ccy", "tol"} -- or {"ok": None, ...} when
    there isn't enough data to judge (no history, no broker positions, no risk_money rows).
    Never raises: this is a monitoring aid, and a failure here must not disturb a tick."""
    out = {"ok": None, "gap": 0.0, "equity_pl": 0.0, "trade_pl": 0.0, "ccy": "", "tol": 0.0}
    try:
        from dashboard.data import ib_client
        acct = STATE.get("account") or {}
        nl, ccy = acct.get("NetLiquidation"), acct.get("_ccy", "")
        hist, _ = store.cache_get("equity_history")
        hist = paper.with_inception(hist or [])
        flows, _ = store.cache_get("cash_flows")
        if not hist or len(hist) < 2 or nl is None:
            return out
        usd_to_base = 1.0 / ib_client._PEG_USD_PER.get(ccy, 1.0)
        adj = paper.deposit_adjusted_series(hist, flows)
        equity_pl = adj[-1] - adj[0]                       # base ccy, deposits netted out

        # trade route: realized (journal x actual $ risked) + unrealized (broker truth)
        with paper._LOCK, paper._conn() as c:
            risk_by_id = dict(c.execute(
                f"SELECT paper_id, risk_money FROM {broker.mirror_table()}").fetchall())
        if not risk_by_id:
            return out                                     # nothing funded yet -- can't judge
        realized_usd = sum(t["realized_r"] * risk_by_id[t["id"]]
                           for t in paper.all_trades()
                           if t["status"] != "OPEN" and t["id"] in risk_by_id)
        unrealized_usd = sum(p.get("profit", 0.0) for p in (STATE.get("positions") or {}).values())
        trade_pl = (realized_usd + unrealized_usd) * usd_to_base

        gap = equity_pl - trade_pl
        tol = max(PNL_CROSSCHECK_MIN_ABS, abs(nl) * PNL_CROSSCHECK_MIN_PCT)
        out.update({"ok": abs(gap) <= tol, "gap": gap, "equity_pl": equity_pl,
                    "trade_pl": trade_pl, "ccy": ccy, "tol": tol})
    except Exception as e:                                 # noqa: BLE001
        log.debug("pnl_crosscheck error: %s", e)
    return out


def compute_today_pnl() -> dict:
    """Today's P&L breakdown: strategy (unrealized + realized), SGOV, interest, FX.
    Returns dict with 'strategy', 'sgov', 'interest', 'fx', 'total', 'breakdown', 'history_30d'.
    Never raises -- partial data is acceptable."""
    out = {
        "strategy": {"unrealized": 0.0, "realized": 0.0, "total": 0.0},
        "sgov": {"value_now": 0.0, "value_start": 0.0, "pnl": 0.0, "rate": None},
        "interest": {"accrued": 0.0, "daily": 0.0},
        "fx": {"impact": 0.0},
        "total": {"equity_start": 0.0, "equity_now": 0.0, "pnl": 0.0, "pct": 0.0},
        "breakdown": [],
        "history_30d": [],
        "ccy": "",
        "as_of": None,
    }
    try:
        import time as _time
        from dashboard.data import ib_client

        acct = STATE.get("account") or {}
        nl = acct.get("NetLiquidation")
        ccy = acct.get("_ccy", "")
        out["ccy"] = ccy

        if nl is None:
            return out

        _fx = STATE.get("fx_usd_per_base")
        usd_to_base = 1.0 / (_fx or ib_client._PEG_USD_PER.get(ccy, 1.0))

        # --- equity start of day (from equity_history, which stores HKD values) ---
        hist, _ = store.cache_get("equity_history")
        hist = hist or []
        today_start_ts = None
        equity_start = None
        now_ts = _time.time()
        today_date = dt.datetime.now(dt.timezone.utc).date()

        for entry in reversed(hist):
            entry_ts = entry[0]
            entry_date = dt.datetime.fromtimestamp(entry_ts, tz=dt.timezone.utc).date()
            if entry_date == today_date:
                today_start_ts = entry_ts
                equity_start = entry[1]
            elif entry_date < today_date:
                break

        if equity_start is None and hist:
            equity_start = hist[-1][1]
            today_start_ts = hist[-1][0]

        # --- strategy P&L ---
        # Broker truth for STRATEGY positions only (mirror-matched; the SGOV shield is not
        # a mirror position and is broken out below). An empty dict means genuinely flat,
        # which is a real 0.0 -- so the old "gpv-estimate" fallback that fired in that case
        # is REMOVED (2026-09-30): it derived strategy value from IBKR's GrossPositionValue,
        # an ABSOLUTE sum, so any shorts in the account made it book phantom strategy
        # losses (the 2026-09-29 unwind showed a fake -2.45M HKD strategy loss on a day the
        # book was flat). Flat is flat; connection failures keep last-good STATE["positions"].
        positions = STATE.get("positions") or {}
        unrealized_usd = sum(p.get("profit", 0.0) for p in positions.values())
        strategy_pnl_hkd = unrealized_usd * usd_to_base
        strategy_source = "broker"

        with paper._LOCK, paper._conn() as c:
            risk_by_id = dict(c.execute(
                f"SELECT paper_id, risk_money FROM {broker.mirror_table()}").fetchall())

        realized_usd = 0.0
        if risk_by_id:
            today_date_str = today_date.isoformat()
            for t in paper.all_trades():
                if t["status"] != "OPEN" and t["id"] in risk_by_id:
                    close_ts = t.get("close_ts") or ""
                    if close_ts and close_ts[:10] == today_date_str:
                        realized_usd += t.get("realized_r", 0.0) * risk_by_id[t["id"]]

        realized_hkd = realized_usd * usd_to_base
        strategy_total = strategy_pnl_hkd + realized_hkd
        out["strategy"] = {
            "unrealized": round(strategy_pnl_hkd, 2),
            "realized": round(realized_hkd, 2),
            "total": round(strategy_total, 2),
            "source": strategy_source,
        }

        # --- SGOV P&L ---
        # Share-aware since 2026-09-30: value_now - value_start is only "yield" while the
        # share count is unchanged -- a share SALE is a cash conversion, not a loss. On
        # 2026-09-29 the short-unwind funding sold 2,150 SGOV mid-day and the panel showed
        # a -1.69M HKD "SGOV yield". Decompose instead: pnl = value delta minus the share
        # delta priced at today's value/share == sh_start * (px_now - px_start). Rows
        # written before 2026-09-30 carry no qty field; without qty evidence assume shares
        # unchanged (correct for every day up to that fix).
        sweep = STATE.get("cash_sweep") or {}
        sgov_now = float(sweep.get("sgov_value_base", 0.0)) if sweep.get("enabled") else 0.0
        sh_now = float(sweep.get("sgov_qty") or 0.0) if sweep.get("enabled") else 0.0
        _tb = STATE.get("tbill_rate")
        sgov_rate = (_tb - 0.07) if _tb else None

        sgov_hist, _ = store.cache_get("sgov_history")
        sgov_hist = sgov_hist or []
        sgov_start = None
        sh_start = None
        for entry in reversed(sgov_hist):
            entry_ts = entry[0]
            entry_date = dt.datetime.fromtimestamp(entry_ts, tz=dt.timezone.utc).date()
            if entry_date == today_date:
                sgov_start = entry[1]
                sh_start = entry[2] if len(entry) > 2 else None
            elif entry_date < today_date:
                break

        if sgov_start is None and sgov_hist:
            sgov_start = sgov_hist[-1][1]
            sh_start = sgov_hist[-1][2] if len(sgov_hist[-1]) > 2 else None

        if sgov_start is None:
            sgov_pnl = 0.0
        elif sh_start and sh_now and sh_start != sh_now:
            px_now = sgov_now / sh_now
            sgov_pnl = sgov_now - sgov_start - (sh_now - sh_start) * px_now
        else:
            sgov_pnl = sgov_now - sgov_start
        out["sgov"] = {
            "value_now": round(sgov_now, 2),
            "value_start": round(sgov_start, 2) if sgov_start is not None else 0.0,
            "pnl": round(sgov_pnl, 2),
            "rate": sgov_rate,
        }

        # --- interest P&L ---
        accrued = float(acct.get("AccruedCash", 0.0) or 0.0) * usd_to_base
        interest_hist, _ = store.cache_get("interest_history")
        interest_hist = interest_hist or []
        interest_start = None
        for entry in reversed(interest_hist):
            entry_ts = entry[0]
            entry_date = dt.datetime.fromtimestamp(entry_ts, tz=dt.timezone.utc).date()
            if entry_date == today_date:
                interest_start = entry[1]
            elif entry_date < today_date:
                break

        if interest_start is None and interest_hist:
            interest_start = interest_hist[-1][1]

        interest_daily = (accrued - interest_start) if interest_start is not None else 0.0
        out["interest"] = {
            "accrued": round(accrued, 2),
            "daily": round(interest_daily, 2),
        }

        # --- FX impact ---
        # For an HKD account trading USD ETFs, FX effects are real: position values
        # fluctuate with USD/HKD. The equity_history records HKD values, so:
        #   equity_change = strategy(HKD) + SGOV + interest + FX + (unexplained)
        # FX is the residual after removing strategy + SGOV + interest from the trading
        # change -- anything the journal can't see (e.g. a manual flatten that was never a
        # journal trade) also lands here, so it stays small or the cross-check complains.
        total_equity_change = (nl - equity_start) if equity_start is not None else 0.0
        # Exclude deposits/withdrawals from P&L -- only trading performance counts.
        # REVISED 2026-09-30: this used to subtract the whole CASH delta
        # (total_equity_change - cash_change), which also swallowed every internal
        # cash<->positions conversion: on 2026-09-29 (SGOV sale + short unwind) it showed
        # a fake +740,803 HKD "trading P&L" on a day equity actually rose +3,713. Subtract
        # only what the cash_flows log recorded as outside money -- the same basis the
        # Total P&L card (nl - base0 - net_flows) already uses.
        flows_today = 0.0
        for _f in (store.cache_get("cash_flows")[0] or []):
            try:
                if dt.datetime.fromtimestamp(int(_f[0]),
                                              tz=dt.timezone.utc).date() == today_date:
                    flows_today += float(_f[1])
            except Exception:                              # noqa: BLE001
                continue
        trading_change = total_equity_change - flows_today
        # --- untracked positions (guard spec G6.2, ADDED 2026-11-23) ---
        # Positions the strategy doesn't own (the unintended shorts) had no line here, so their
        # whole daily move landed in the "FX" residual: on 2026-11-23 the panel showed
        # "FX (HKD/USD): HKD -3,736" on a day USD/HKD barely moved -- it was the shorts losing
        # as the market rallied. Price them against a day-open snapshot of their marks.
        untracked_pnl = untracked_day_pnl(STATE.get("untracked_positions") or [],
                                          today_date.isoformat(), usd_to_base, ccy)
        out["untracked"] = {"pnl": round(untracked_pnl, 2)}
        # FX & other = residual after removing strategy + SGOV + interest + untracked. Still
        # catches what nothing above can see (an untracked position CLOSED today, FX).
        fx_impact = trading_change - strategy_total - sgov_pnl - interest_daily - untracked_pnl
        out["fx"] = {"impact": round(fx_impact, 2)}

        # --- total (excludes cash deposits/withdrawals) ---
        pnl = trading_change
        pct = (pnl / equity_start * 100.0) if equity_start and equity_start > 0 else 0.0
        out["total"] = {
            "equity_start": round(equity_start, 2) if equity_start is not None else 0.0,
            "equity_now": round(nl, 2),
            "pnl": round(pnl, 2),
            "pct": round(pct, 2),
        }

        # --- breakdown (for stacked bar) ---
        total_abs = (abs(strategy_total) + abs(sgov_pnl) + abs(interest_daily)
                     + abs(untracked_pnl) + abs(fx_impact))
        if total_abs > 0:
            out["breakdown"] = [
                {"label": "Strategy", "value": round(strategy_total, 2),
                 "pct": round(strategy_total / total_abs * 100, 1)},
                {"label": "Cash shield", "value": round(sgov_pnl, 2),
                 "pct": round(sgov_pnl / total_abs * 100, 1)},
                {"label": "Interest", "value": round(interest_daily, 2),
                 "pct": round(interest_daily / total_abs * 100, 1)},
                {"label": "FX & other", "value": round(fx_impact, 2),
                 "pct": round(fx_impact / total_abs * 100, 1)},
            ]
            if abs(untracked_pnl) > 0.005:
                out["breakdown"].insert(1, {
                    "label": "Untracked (not strategy)", "value": round(untracked_pnl, 2),
                    "pct": round(untracked_pnl / total_abs * 100, 1)})

        # --- per-position today P&L ---
        _day_snap_data, _ = store.cache_get("position_day_open")
        _day_snap_date = (_day_snap_data or {}).get("date") if _day_snap_data else None
        _day_snap = (_day_snap_data or {}).get("snap", {})
        _today_str = today_date.isoformat()
        per_pos = []
        if _day_snap_date == _today_str and _day_snap and positions:
            for _pid, _p in positions.items():
                _sym = _p.get("symbol", "?")
                _dir = _p.get("direction", "long")
                _entry = _p.get("open", 0)
                _now_px = _p.get("current_price")
                _vol = _p.get("volume", 0)
                _s = _day_snap.get(str(_pid))
                if _s and _now_px and _s.get("price"):
                    _open_px = _s["price"]
                    _day_chg = ((_now_px - _open_px) / _open_px * 100) if _open_px else 0
                    _day_pnl_usd = (_now_px - _open_px) * _vol if _dir == "long" \
                        else (_open_px - _now_px) * _vol
                    _day_pnl = _day_pnl_usd * usd_to_base
                    per_pos.append({
                        "symbol": _sym, "direction": _dir,
                        "entry": _entry, "current": _now_px,
                        "day_chg_pct": round(_day_chg, 2),
                        "day_pnl": round(_day_pnl, 2),
                    })
                else:
                    per_pos.append({
                        "symbol": _sym, "direction": _dir,
                        "entry": _entry, "current": _now_px,
                        "day_chg_pct": None, "day_pnl": None,
                    })
            per_pos.sort(key=lambda x: abs(x.get("day_pnl") or 0), reverse=True)
        out["per_position_today"] = per_pos

        # --- 30-day history ---
        daily_hist, _ = store.cache_get("daily_pnl_history")
        daily_hist = daily_hist or []
        out["history_30d"] = daily_hist[-30:]

        out["as_of"] = dt.datetime.now(dt.timezone.utc).isoformat()

    except Exception as e:
        log.debug("compute_today_pnl error: %s", e)
    return out


def record_daily_pnl_snapshot() -> None:
    """Record a daily P&L snapshot for historical tracking. Called from refresh_cheap().

    Stores RAW values (NL, strategy unrealised, interest, SGOV) as absolute snapshots.
    Cash-flow exclusion and delta computation happen at *render* time in the chart so
    that a new deposit doesn't retroactively break historical entries."""
    try:
        import time as _time
        now_ts = _time.time()
        today_date = dt.datetime.now(dt.timezone.utc).date()

        acct = STATE.get("account") or {}
        nl = acct.get("NetLiquidation")
        if nl is None:
            return

        from dashboard.data import ib_client
        ccy = acct.get("_ccy", "")
        _fx = STATE.get("fx_usd_per_base")
        usd_to_base = 1.0 / (_fx or ib_client._PEG_USD_PER.get(ccy, 1.0))

        positions = STATE.get("positions") or {}
        unrealized_usd = sum(p.get("profit", 0.0) for p in positions.values())

        sweep = STATE.get("cash_sweep") or {}
        sgov_now = float(sweep.get("sgov_value_base", 0.0)) if sweep.get("enabled") else 0.0
        _tb = STATE.get("tbill_rate")
        sgov_rate = (_tb - 0.07) if _tb else None
        accrued = float(acct.get("AccruedCash", 0.0) or 0.0)

        daily_hist, _ = store.cache_get("daily_pnl_history")
        daily_hist = daily_hist or []

        entry_date = today_date.isoformat()
        entry = [now_ts, entry_date,
                 round(unrealized_usd * usd_to_base, 2),
                 round(sgov_now, 2),
                 round(accrued * usd_to_base, 2),
                 round(float(nl), 2)]

        if daily_hist and daily_hist[-1][1] == entry_date:
            daily_hist[-1] = entry
        else:
            daily_hist.append(entry)

        store.cache_set("daily_pnl_history", daily_hist[-30:])

        interest_hist, _ = store.cache_get("interest_history")
        interest_hist = interest_hist or []
        interest_entry = [now_ts, round(accrued * usd_to_base, 2)]
        if interest_hist and dt.datetime.fromtimestamp(interest_hist[-1][0], tz=dt.timezone.utc).date() == today_date:
            interest_hist[-1] = interest_entry
        else:
            interest_hist.append(interest_entry)
        store.cache_set("interest_history", interest_hist[-3000:])

    except Exception as e:
        log.debug("record_daily_pnl_snapshot error: %s", e)


# ADDED 2026-07-30, alongside the same-day fix for OPEN positions' stale price (see
# ib_exec.py::live_positions()'s current_price). PENDING (not-yet-funded) signals have no
# broker position to read a live mark from, so they were still falling back to STATE["live"]'s
# WEEKLY-bar price for a pure IB deployment (no MT5) -- the exact same staleness, just for
# trades that haven't been funded yet rather than ones that have. ib_client.get_stock_tick()
# (a live/delayed quote via reqTickersAsync, independent of holding a position) already
# existed and was already used by the sleeve's spread guard, just never for display. Scoped to
# ONLY the instruments with a genuinely pending trade right now (typically 0-5, not the full
# ~22-instrument universe) to avoid extra IBKR API load on instruments nothing is waiting on.
def _refresh_pending_ticks() -> None:
    if not broker.is_ib():
        return   # MT5's STATE["live"] is already tick-fresh via _score_one(); nothing to do
    try:
        from dashboard.core import paper
        pending_keys = {t["instrument"] for t in paper.all_trades()
                        if t["status"] == "OPEN" and t["id"] not in broker.executed_ids()}
    except Exception as e:
        log.debug("_refresh_pending_ticks: could not list pending trades: %s", e)
        return
    if not pending_keys:
        return
    from dashboard.data import ib_client
    from dashboard.instruments import active_by_key
    _live = dict(STATE["live"])
    got = 0
    for key in pending_keys:
        try:
            # UCITS-swap instruments (EIMI/CSPX on LSEETF...) only qualify with
            # primaryExchange, exactly like the order path's _stock_contract_for().
            # Without it every cycle threw IB error 200 -> a RED notable event ->
            # a Telegram push for each unfunded signal (~85s apart, all session).
            inst = active_by_key(key)
            tick = ib_client.get_stock_tick(
                key, primary_exchange=(inst.ib_exchange if inst else ""))
        except Exception as e:
            log.debug("_refresh_pending_ticks: get_stock_tick(%s) failed: %s", key, e)
            continue
        if tick and tick.get("mid"):
            # Same shape _score_one() already writes, so _trade_card()'s existing
            # STATE["live"] fallback needs no changes to pick this up.
            _live[key] = {"price": tick["mid"], "src": "ib-tick",
                          "spread": tick.get("spread"), "age": 0.0}
            got += 1
    STATE["live"] = _live
    # Visibility, not just silent success/failure -- if this account has no real-time
    # market-data subscription for these symbols, get_stock_tick() returns None for
    # every one of them (a normal, already-handled case, not an error) and it's worth
    # being able to SEE that from the log rather than guess.
    log.info("pending-tick refresh: %d/%d instrument(s) got a fresh IB quote (%s)",
             got, len(pending_keys), ", ".join(sorted(pending_keys)))


def _open_position_instruments() -> list:
    """ADDED 2026-08-19: any instrument with a currently-OPEN paper trade that ISN'T in
    the active universe (e.g. a UCITS-swap-retired key like the old EEM/SPY/etc) --
    confirmed live: after the swap + a dashboard restart, an open position on a retired
    key lost its chart/deterministic-facts/Details-dialog content entirely (STATE
    caches are seeded from the PREVIOUS in-memory STATE each cycle, so they only go
    empty on a restart -- the swap alone didn't break anything until this session's own
    Stage 3/live-carryover redeploys cleared them, and a retired key can never be
    re-populated by active_universe() alone again). Still needs live price/chart/facts
    refresh so its trade card doesn't go blank while the position winds down naturally
    -- execution (reconcile/reprotect/close) already worked fine via active_by_key();
    this is the DISPLAY side of that same "keep resolvable" precedent."""
    active_keys = {i.key for i in active_universe()}
    seen: set[str] = set()
    out = []
    for t in paper.all_trades():
        if t["status"] != "OPEN":
            continue
        key = t["instrument"]
        if key in active_keys or key in seen:
            continue
        inst = active_by_key(key)
        if inst is not None:
            out.append(inst)
            seen.add(key)
    return out


_FP_AUDIT_KEY = "llm_fp_audit"


def _fp_audit_tick() -> None:
    """FINGERPRINT-CHURN AUDIT (2026-09-29). After the llm_min tick-gate fix,
    refresh_llm() only evaluates every ~30min, and its skip rows are throttled
    to reason transitions -- so scan_metrics alone can no longer show WHEN
    signals/headlines actually churned between evaluations. Called from
    refresh_cheap() (~1/min): recomputes both scan fingerprints and updates ONE
    in-place cache row -- zero table growth, unlike the per-tick journal rows
    this replaced -- with per-UTC-day counters:

      evals          fingerprint evaluations (one per cheap refresh)
      deltas         full-fp changes (scan-triggering events, pre-debounce)
      score_deltas   score-only fp changes  (deltas - score_deltas = churn
                     caused by HEADLINES alone, which should_scan skips)
      last_delta_ts  when churn was last DETECTED (<=1min sampling error)

    Exposed on /status as fp_audit."""
    try:
        scores = list(STATE["scores"].values())
        if not scores:
            return
        ranked = rank(scores)
        fp = board_scan.scan_fingerprint(ranked, STATE.get("news") or [],
                                         _position_keys())
        sfp = board_scan.score_fingerprint(ranked, _position_keys())
        a, _ = store.cache_get(_FP_AUDIT_KEY)
        a = a if isinstance(a, dict) else {}
        now = _now()
        if a.get("day") != now.strftime("%Y-%m-%d"):
            prev = ({k: a.get(k) for k in ("day", "evals", "deltas", "score_deltas")}
                    if a.get("day") else None)
            # carry fp/sfp across the rollover so midnight itself never counts
            # as a delta; prev keeps yesterday's totals for inspection.
            a = {"day": now.strftime("%Y-%m-%d"),
                 "evals": 0, "deltas": 0, "score_deltas": 0,
                 "fp": a.get("fp"), "sfp": a.get("sfp")}
            if prev:
                a["prev"] = prev
        a["evals"] = int(a.get("evals") or 0) + 1
        a["last_eval_ts"] = now.isoformat(timespec="seconds")
        if a.get("fp") != fp:
            a["deltas"] = int(a.get("deltas") or 0) + 1
            a["last_delta_ts"] = a["last_eval_ts"]
            a["fp"] = fp
        if a.get("sfp") != sfp:
            a["score_deltas"] = int(a.get("score_deltas") or 0) + 1
            a["sfp"] = sfp
        store.cache_set(_FP_AUDIT_KEY, a)
    except Exception as e:
        log.debug("fp audit: %s", e)


def refresh_cheap() -> None:
    """Fetch prices + compute deterministic scores for every instrument."""
    # build into LOCAL dicts, then reassign atomically -- never mutate the live STATE
    # dicts in place, or a UI panel iterating them races ("dict changed size during iteration").
    _sources, _scores, _live, _spark = (dict(STATE["sources"]), dict(STATE["scores"]),
                                        dict(STATE["live"]), dict(STATE["spark"]))
    universe = active_universe() + _open_position_instruments()
    with ThreadPoolExecutor(max_workers=8) as ex:
        for key, score, source, live_px, live_src, spread, age, spark_v in ex.map(_score_one, universe):
            _sources[key] = source
            if score is not None:
                _scores[key] = score
            if live_px is not None:
                _live[key] = {"price": live_px, "src": live_src, "spread": spread, "age": age}
            if spark_v:
                _spark[key] = spark_v
    STATE["sources"], STATE["scores"], STATE["live"], STATE["spark"] = _sources, _scores, _live, _spark
    STATE["mt5_available"] = mt5_client.is_available()
    try:
        _pos = broker.live_positions()                 # None on connection failure
        if _pos is not None:                           # keep last-good on a failed read
            STATE["positions"] = _pos
            # Snapshot each position's price at start-of-day for today's P&L breakdown.
            # Only writes ONCE per calendar day (checked via cache timestamp).
            try:
                import time as _snap_t
                _today_str = dt.datetime.now(dt.timezone.utc).date().isoformat()
                _existing, _ets = store.cache_get("position_day_open")
                _existing_date = (_existing or {}).get("date") if _existing else None
                if _existing_date != _today_str:
                    _snap = {}
                    for _pid, _p in _pos.items():
                        _px = _p.get("current_price")
                        if _px and _px > 0:
                            _snap[str(_pid)] = {"price": _px, "qty": _p.get("volume", 0),
                                                 "dir": _p.get("direction", "long")}
                    if _snap:
                        store.cache_set("position_day_open", {"date": _today_str, "snap": _snap})
                        log.info("position_day_open: snapshotted %d positions for %s",
                                 len(_snap), _today_str)
            except Exception as _snap_err:
                log.debug("position_day_open snapshot error: %s", _snap_err)
    except Exception as e:
        log.debug("live_positions error: %s", e)
    _refresh_pending_ticks()
    # broker-agnostic status for the header (computed here so the UI thread never
    # blocks on a broker call). Under BROKER=ib this is the IBKR gateway/account.
    STATE["broker_name"] = broker.name()
    try:
        STATE["broker_conn"] = broker.connection()
    except Exception as e:
        STATE["broker_conn"] = None
        log.debug("broker.connection error: %s", e)
    # ADDED 2026-08-25: cache equity/portfolio-room here too, same reasoning as
    # broker_conn just above ("computed here so the UI thread never blocks on a broker
    # call") -- confirmed via a live faulthandler dump that health_banner() calling
    # broker.equity_usd() directly during main_page()'s render was blocking the ENTIRE
    # uvicorn event loop for up to _run()'s 30s timeout (ib_client.py's Future.result()
    # is a genuine thread-blocking wait, not an await) whenever the gateway was slow or
    # unreachable -- explains the recurring multi-minute "unhealthy" cycles on both
    # paper and live. health_banner() now reads these cached values instead.
    if broker.is_ib():
        try:
            STATE["equity_usd"] = broker.equity_usd()
            STATE["portfolio_room_usd"] = broker.portfolio_room_usd()
        except Exception as e:
            log.debug("equity/portfolio_room cache error: %s", e)
        # ADDED 2026-08-28: the REAL account FX rate, cached here for the same reason as
        # everything else in this block -- portfolio_panel() converts USD position P&L into
        # the account's base currency on the render path, and must never make a broker call
        # there. It previously used ib_client._PEG_USD_PER's hardcoded 1/7.80, which is
        # 0.51% off the actual rate (measured live: 7.8399 HKD/USD) -- small, but it made
        # displayed P&L disagree with IBKR's own figures for no reason now that the real
        # rate is reliably available (see ib_client.fx_rate_from_account).
        try:
            _ccy = (STATE.get("account") or {}).get("_ccy") or ""
            if _ccy and _ccy != "USD":
                from dashboard.data import ib_client as _ibc
                STATE["fx_usd_per_base"] = _ibc.fx_to_usd(_ccy)
        except Exception as e:                     # noqa: BLE001 -- panel falls back to the peg
            log.debug("fx rate cache error: %s", e)
    else:
        STATE["equity_usd"] = None
        STATE["portfolio_room_usd"] = None
    # ADDED 2026-11-21 (IBKR_LONG_ONLY_GUARD_SPEC G6.1): broker positions the strategy does
    # NOT own (orphan-order fills, manual trades, any short). Computed here so the render path
    # never calls the broker; None on a failed read keeps last-good.
    if broker.is_ib():
        try:
            from dashboard.data import ib_client as _ibc_u
            from dashboard.execution import ib_exec as _ibx_u
            from dashboard.core import reconcile as _rec_u
            _items = _ibc_u.broker_portfolio_items()
            if _items is not None:
                STATE["untracked_positions"] = _rec_u.untracked_positions(
                    _items, _ibx_u.mirrored_open_symbols(),
                    excluded_symbols=_ibx_u.shield_symbols())
        except Exception as e:                     # noqa: BLE001
            log.debug("untracked_positions error: %s", e)
    # broker reconciliation: on every FRESH connection (login/reconnect -- see
    # ib_client.reconcile_needed()) PLUS periodically (RECONCILE_PERIODIC_SEC) even on a
    # long-lived, never-reconnecting connection. FIXED 2026-07-21: this used to run ONLY on
    # a fresh connection -- once STATE["reconcile"] recorded a real mismatch (CWB's ghost
    # entry), it stayed showing "mismatch found" in the System Health banner INDEFINITELY
    # (surviving any number of browser refreshes, since a page reload just re-renders
    # whatever STATE currently holds) until the app happened to get ANOTHER fresh IB
    # connection -- which, on a stable connection, could be a very long time. The underlying
    # ghost had already been fixed; the UI just had no way to notice without a lucky/forced
    # reconnect. A periodic re-check keeps this reflecting TRUE current state on its own.
    if broker.is_ib():
        try:
            from dashboard.data import ib_client
            if ib_client.reconcile_needed() or reconcile_due(STATE.get("_reconcile_last_ts"), _now()):
                from dashboard.core import reconcile
                STATE["reconcile"] = reconcile.reconcile_with_broker()
                STATE["_reconcile_last_ts"] = _now()
                ib_client.mark_reconciled()
        except Exception as e:
            log.debug("reconcile error: %s", e)
    # keep last-good account: a momentary gateway/connection hiccup returns None ->
    # don't clobber the cached balances (the panel would flash "data unavailable").
    # SANITY GUARD, confirm-then-accept (2026-07-10, same pattern as equity_history's guard
    # below): "is not None" alone let a genuinely wrong reading straight through -- found live,
    # a second managed account under this login clobbered account_summary()'s output to all
    # zeros (now fixed in ib_client.py, but this is the layer that should have caught the
    # SYMPTOM regardless of which underlying cause produces it next time). A NetLiquidation
    # that suddenly reads implausibly (drops >50% or hits exactly 0 vs the last-good value) is
    # held pending -- STATE["account"] keeps the last-good reading -- and only accepted once
    # the SAME anomalous value repeats on the next cycle (a real, sustained change), same as a
    # transient blip gets silently discarded if the next reading reverts to normal.
    try:
        _acct = broker.account_summary()
        _prev_nl = (STATE.get("account") or {}).get("NetLiquidation")
        if _acct and _acct.get("NetLiquidation") is not None:
            _new_nl = float(_acct["NetLiquidation"])
            if is_nl_implausible(_new_nl, _prev_nl):
                _pending, _ = store.cache_get("account_pending_anomaly")
                _pending_val = _pending.get("val") if _pending else None
                if pending_confirms(_pending_val, _new_nl):
                    STATE["account"] = _acct         # confirmed on 2 consecutive reads -> accept
                    # F3 2026-08-26: record WHEN the broker data was actually read -- /status's
                    # ok-verdict now requires freshness so a cached snapshot can't read green
                    # (found live: a stuck gateway login left the dashboard reporting cached
                    # NAV as ok:true for hours, masking the outage during diagnosis)
                    STATE["acct_ts"] = int(dt.datetime.now().timestamp())
                    store.cache_set("account_pending_anomaly", None)
                    log.warning("account_summary: CONFIRMED sustained change %.2f -> %.2f",
                                _prev_nl, _new_nl)
                else:
                    store.cache_set("account_pending_anomaly", {"val": _new_nl})
                    log.warning("account_summary: implausible NetLiquidation %.2f (prev %.2f) "
                               "-- held pending confirmation, keeping last-good on screen",
                               _new_nl, _prev_nl)
                    # do NOT update STATE["account"] -- last-good value stays displayed
            else:
                store.cache_set("account_pending_anomaly", None)
                STATE["account"] = _acct
                STATE["acct_ts"] = int(dt.datetime.now().timestamp())   # see F3 note above
    except Exception as e:
        log.debug("account_summary error: %s", e)
    # record an equity (NetLiq) snapshot for the portfolio line chart (throttled ~10min)
    try:
        acct = STATE.get("account")
        if acct and acct.get("NetLiquidation") is not None:
            import time as _time
            hist, _ts = store.cache_get("equity_history")
            hist = hist or []
            now_s = int(_time.time())
            new_val = round(float(acct["NetLiquidation"]), 2)
            # SANITY GUARD, confirm-then-accept: a single implausible jump (>50% either way vs
            # the last recorded point) is held as a PENDING candidate rather than recorded or
            # discarded outright. If the NEXT reading confirms the same new level, it's a real,
            # sustained change (a deposit/withdrawal, not a one-off glitch) -- record it AND log
            # the jump as a cash flow so portfolio_panel's Total P&L can net it out (a deposit is
            # not trading profit). If the next reading reverts to the old level instead, the
            # pending candidate is dropped as transient noise.
            # Root-caused 2026-07-02: a stray value of 40 (the LIVE account's balance, ~HKD 1M
            # vs the correct paper value) got recorded here during the mode-isolation bug (now
            # fixed -- see HANDOFF), corrupting both the equity chart and the drawdown-from-peak
            # line at that point. Root-caused again 2026-07-08: the original one-shot-reject
            # version of this guard permanently stuck the chart after a REAL HKD 10,000 deposit,
            # since every future reading was >2x the stale pre-deposit baseline forever.
            # Root-caused a THIRD time 2026-07-10: this check's `new_val > 0` condition meant a
            # drop TO zero/negative was never flagged as implausible at all (it short-circuited
            # to False, skipping the check entirely) -- a genuinely wrong zero reading (the
            # account_summary multi-account bug, see HANDOFF) sailed straight into equity_history
            # unflagged. Now checks the PREVIOUS point's validity instead, so new_val<=0 is
            # explicitly caught. (The account_summary()-level guard above now also blocks a bad
            # zero from ever reaching STATE["account"] in the first place -- this is defense in
            # depth for whatever still gets through, or a genuine real-world case.)
            # Root-caused a FOURTH time 2026-07-10: the fixed 0.5x-2.0x band only ever caught
            # LARGE jumps (it correctly flagged this account's ~10x deposit), but would silently
            # miss a routine ~30% monthly contribution (the user's actual funding plan) once the
            # account is big enough -- letting a real deposit get counted as fake trading P&L.
            # is_equity_jump_implausible() tightens this to catch ANY unexplained change while
            # flat (no open positions -- see its docstring).
            # Root-caused a FIFTH time 2026-07-27: that 07-10 fix only closed the FLAT case;
            # with positions open (the normal state -- this account holds 9-10 ETFs
            # continuously) a real HKD 30,000 deposit still sailed through the wide ratio band
            # and was booked as profit. detect_external_cash_flow() replaces the magnitude
            # guess with the structural cash-vs-position-value signature (see its case table),
            # which is size-independent and works with positions open. The magnitude heuristic
            # stays as a FALLBACK for legacy history entries that predate cash/GPV being
            # recorded, and for any broker that doesn't report those fields.
            _ccy = acct.get("_ccy", "")
            _cash, _gpv = acct.get("TotalCashValue"), acct.get("GrossPositionValue")
            _prev_cash = hist_cash_gpv(hist[-1])[0] if hist else None
            # prev_nl = the previous row's NetLiq (always present, legacy rows too);
            # 2026-09-30: detector now works on (NL, cash) only -- see its docstring.
            ext_flow = (detect_external_cash_flow(hist[-1][1], _prev_cash, new_val, _cash,
                                                  new_val)
                        if hist else None)
            implausible = bool(hist) and (
                ext_flow is not None
                or is_equity_jump_implausible(new_val, hist[-1][1], _gpv))
            if implausible:
                pending, _pts = store.cache_get("equity_pending_jump")
                _pv = pending.get("val") if pending else None
                # "is not None" not truthiness -- 0 is a legitimate (if rare) value to confirm,
                # and `pending.get("val")` alone treats 0 as falsy = "no pending value", which
                # would leave a genuine confirmed drop-to-zero stuck in pending limbo forever.
                if (_pv is not None and (0.95 <= new_val / _pv <= 1.05 if _pv
                                          else new_val == 0)):
                    flows, _fts = store.cache_get("cash_flows")
                    flows = flows or []
                    # Prefer the cash-derived amount -- it isolates the external money and
                    # leaves market drift in P&L where it belongs (see the function docstring).
                    amount = ext_flow if ext_flow is not None else (new_val - hist[-1][1])
                    flows.append([now_s, round(amount, 2), _ccy])
                    store.cache_set("cash_flows", flows[-500:])
                    hist.append([now_s, new_val, _ccy, _cash, _gpv])
                    store.cache_set("equity_history", _thin_history(hist))
                    store.cache_set("equity_pending_jump", None)
                    log.warning("equity_history: CONFIRMED sustained jump %.2f -> %.2f -- "
                               "recorded %+.2f as a cash flow (%s), not P&L",
                               hist[-2][1] if len(hist) > 1 else 0.0, new_val, amount,
                               "cash signature" if ext_flow is not None else "magnitude fallback")
                    notable_events.record(
                        f"cash flow {amount:+,.2f} {_ccy} detected and excluded from P&L "
                        f"({'cash signature' if ext_flow is not None else 'magnitude fallback'})",
                        level="info")
                else:
                    store.cache_set("equity_pending_jump", {"val": new_val, "ts": now_s})
                    log.warning("equity_history: implausible snapshot %.2f (prev %.2f) -- "
                               "held pending confirmation, not recorded yet", new_val, hist[-1][1])
            else:
                store.cache_set("equity_pending_jump", None)  # back to normal: clear any pending
                # 2026-10-03: was `_last_date != _today` (one point per UTC day, from
                # 2aabd62) -- see the EQUITY_SNAPSHOT_MIN_SEC block for what that cost.
                # Now a real cadence throttle again, with progressive decimation instead of
                # truncation so long history survives the 3000-point budget.
                if _should_snapshot(hist[-1][0] if hist else None, now_s):
                    hist.append([now_s, new_val, _ccy, _cash, _gpv])
                    store.cache_set("equity_history", _thin_history(hist))
    except Exception as e:
        log.debug("equity_history error: %s", e)
    STATE["conn"] = mt5_client.connection_status()
    if STATE["conn"] and STATE["conn"]["ping_ms"] > 300:
        log.warning("MT5 link: %s ping %.0fms (high)", STATE["conn"]["server"],
                    STATE["conn"]["ping_ms"])
    STATE["calls_today"] = store.calls_today()
    _calibrate_mt5_offset()
    # Layer 2 (2026-07-27): independent P&L cross-check -- see pnl_crosscheck(). Runs on the
    # cheap-refresh cadence (all local reads: SQLite + STATE, no broker round-trip), and
    # alerts ONCE per transition into a divergent state rather than every tick.
    try:
        _xc = pnl_crosscheck()
        _was_ok = (STATE.get("pnl_crosscheck") or {}).get("ok")
        STATE["pnl_crosscheck"] = _xc
        if _xc["ok"] is False and _was_ok is not False:
            notable_events.record(
                f"P&L cross-check DIVERGED: equity route {_xc['equity_pl']:+,.0f} vs trade "
                f"route {_xc['trade_pl']:+,.0f} {_xc['ccy']} (gap {_xc['gap']:+,.0f}, "
                f"tolerance {_xc['tol']:,.0f}) -- most likely an unrecorded deposit/withdrawal "
                f"being counted as trading profit; check the Cash flows dialog",
                level="warning")
    except Exception as e:                                 # noqa: BLE001
        log.debug("pnl_crosscheck wiring error: %s", e)
    # Record daily P&L snapshot for today's breakdown display
    try:
        record_daily_pnl_snapshot()
    except Exception as e:
        log.debug("daily_pnl_snapshot error: %s", e)
    STATE["last_cheap"] = _now()
    live = STATE["live"]
    n_mt5 = sum(1 for v in live.values() if v.get("src") == "mt5-tick")
    log.info("cheap refresh: %d scored, data source = %s (%d/%d MT5-tick)",
             len(STATE["scores"]),
             "MT5" if n_mt5 else ("yfinance" if live else "none"),
             n_mt5, len(live))
    # ADDED 2026-08-25: MUST run before reprotect_naked_positions()/close_expired_trades()/
    # resolve_open() below -- the inverse gap: a real broker position whose paper_trades row
    # ALREADY resolved (e.g. EXPIRED) without a real closing order ever executing, because
    # close_expired_trades() lost the broker-unreachable race on some earlier cycle and never
    # gets a second chance once status leaves 'OPEN' (see heal_flagged_positions()'s
    # docstring; confirmed live: EEM #27, orphaned during the 2026-08-21..25 dashboard-hang
    # incident). Reopens it with a fresh horizon so the checks below can act on it for real.
    # DISABLED 2026-08-31 -- this call created a RUNAWAY ORDER LOOP. Confirmed live on paper:
    # every ~75s it reopened #150 HYD (whose price was already past its stop), which made
    # reprotect_naked_positions() below immediately fire a MARKET SELL ("flatten order sent"),
    # after which resolve_open() re-resolved it to LOSS -- so the next tick flagged it again.
    # ~96 iterations drove HYD to -6,336 shares SHORT against a local record of +66 LONG and
    # pushed GrossPositionValue to 4.7x the account's own NAV. The fabricated cash/GPV deltas
    # that produced also fooled detect_external_cash_flow() into logging 40 phantom ~103k HKD
    # "deposits", which is how this surfaced: Total P&L read -4,751,290 HKD (-82%).
    # RE-ENABLED 2026-09-05 (user-directed: broker data is the source of reference, and a
    # position the broker really holds must self-heal even when the local record calls it
    # resolved). Every precondition the 2026-08-31 note demanded is now met:
    #   GUARD 1 -- never reopens a trade whose price is already past its own SL/TP. This was
    #             THE loop: reopen -> reprotect flattens -> resolve re-resolves -> reopen.
    #   GUARD 2 -- never reopens when the broker's direction contradicts the trade's, so
    #             corrupt state (paper's HYD: +66 recorded vs -6,402 held) is refused.
    #   GUARD 3 -- one heal per paper_id per HEAL_COOLDOWN_H (6h).
    #   GUARD 4 -- HEAL_MAX_PER_CYCLE ceiling per refresh, bounding any hole not yet known;
    #             the 2026-08-31 damage came from ~96 iterations, not one bad heal.
    #   flatten path -- manual_close_position() now re-reads the REAL broker position and
    #             sizes/sides off it, so it cannot sell shares that aren't held.
    # The note also required existing flagged positions be reconciled BEFORE re-enabling:
    # verified on both accounts the same day -- live U12991898 had 0 flagged, paper DUK968178
    # had exactly 1 (#147 CPER, price 39.89 between its 38.17 SL and 42.61 TP, direction
    # matching a real 453-share long) which is precisely the healable shape this is for.
    try:
        # bookkeeping first: reprotect_naked_positions() below sizes its replacement bracket
        # off ib_mirror.qty, so a stale qty means even a correctly-armed bracket under-covers
        # the real position. Never sends an order itself.
        qty_logs = broker.heal_mirror_quantities()
        if qty_logs:
            log.info("mirror-qty heal: %d correction(s) this refresh", len(qty_logs))
    except Exception as e:
        log.exception("heal_mirror_quantities error: %s", e)
    try:
        heal_logs = broker.heal_flagged_positions()
        if heal_logs:
            log.info("flagged-position heal: %d action(s) this refresh", len(heal_logs))
    except Exception as e:
        log.exception("heal_flagged_positions error: %s", e)
    # ADDED 2026-08-18: MUST run before close_expired_trades()/resolve_open() below -- a
    # resting TP/SL bracket can vanish at the broker independent of anything this app does
    # (confirmed live: a paper-gateway session drop lost a sleeve trade's bracket, leaving a
    # real funded position naked for weeks). If that position's price has ALSO already
    # crossed its horizon or its own stored tp/sl, we want the REAL broker-truth close to
    # happen here first, not a price-only inference downstream. See HANDOFF.md 2026-08-18.
    try:
        naked_logs = broker.reprotect_naked_positions()
        if naked_logs:
            log.info("naked-position check: %d action(s) this refresh", len(naked_logs))
    except Exception as e:
        log.exception("reprotect_naked_positions error: %s", e)
    # ADDED 2026-08-17: MUST run before paper.resolve_open() below -- resolve_open() is a
    # pure, broker-independent price/horizon check that can mark a funded core-method trade
    # EXPIRED from OHLC data alone, with no real closing order ever submitted (IBKR has no
    # native time-based auto-close, unlike SL/TP which are real resting broker orders).
    # close_expired_trades() actively closes it for real FIRST, on this same cycle, so
    # resolve_open() never gets to "win the race" against an actual broker action -- mirrors
    # exactly how sleeve.py pads its own horizon_end (TIME_CAP_DAYS*1.5) to guarantee its
    # dynamic exit always fires before resolve_open()'s check would. Confirmed live: without
    # this ordering, this exact race silently orphaned 5 real LIVE + 1 real PAPER position for
    # days -- see HANDOFF.md 2026-08-17.
    try:
        exp_logs = paper.close_expired_trades()
        if exp_logs:
            log.info("closed %d expired core trade(s) this refresh", len(exp_logs))
    except Exception as e:
        log.exception("close_expired_trades error: %s", e)
    # resolve any open paper trades against the fresh price action. Use DAILY
    # bars (covers the multi-week weekly horizon; M1 only spans ~34 days).
    try:
        try:
            _executed_ids = broker.executed_ids()
        except Exception:                          # noqa: BLE001 -- best-effort tag, never block resolution
            _executed_ids = None
        # C1 (RETRO_2FA_TRADES_2026-12-17 §9): get_resolution_ohlc = the same 1y daily bars;
        # with RESOLVE_SANE_BARS=1 only completed days, implausible highs / lows pulled back.
        n = paper.resolve_open(get_resolution_ohlc, executed_ids=_executed_ids)
        STATE["paper_resolved"] = n
        if n:
            log.info("resolved %d paper trade(s) this refresh", n)
        # F3 shadow ledger (2026-11-21): resolve approved + blocked signals' shadow rows with the
        # same resolver (at most hourly; never blocks the cycle).
        from dashboard.core import shadow as _shadow
        _shadow.resolve_open(get_resolution_ohlc)
    except Exception as e:
        STATE["paper_resolved"] = f"resolve error: {e}"
        log.exception("paper resolution error: %s", e)
    # keep the demo account in step (close positions whose paper trade resolved)
    try:
        broker.sync_closures()
    except Exception as e:
        log.exception("executor closure sync error: %s", e)
    # Panic-MR sleeve (SLEEVE_ENABLED + Phase-2 equity gated; no-ops otherwise). Runs here
    # (LLM-independent cycle), not the board-scan block -- the sleeve's signal is pure
    # price/VIX/RSI/ADX, no LLM involved. Exits checked BEFORE new entries each cycle.
    try:
        dyn_logs = sleeve.close_expired_sleeves()
        sig_logs = sleeve.place_sleeve_signals(broker.equity_usd())
        if dyn_logs or sig_logs:
            STATE["sleeve_logs"] = dyn_logs + sig_logs
            broker.mirror_new()                       # place the new entry's bracket promptly
    except Exception as e:
        log.exception("sleeve error: %s", e)
    # keep idle cash in USD (opt-in CASH_USD=1): clears the USD margin debit + earns
    # USD interest. Runs BEFORE the SGOV sweep so the debit is cleared first.
    try:
        _fx = broker.keep_cash_usd()                   # keep last-good unless the read succeeded
        if _fx.get("enabled") is False or _fx.get("ok"):
            STATE["fx_usd"] = _fx
    except Exception as e:
        log.debug("keep-cash-usd error: %s", e)
    # park idle cash in SGOV (opt-in CASH_SWEEP=1); strategy always keeps a buffer
    try:
        _cs = broker.sweep_cash()
        if _cs.get("enabled") is False or _cs.get("ok"):
            STATE["cash_sweep"] = _cs
        elif _cs.get("log"):
            # On failure, keep last-good STATE so the pie chart retains SGOV position data;
            # only log the warning for operator visibility.
            log.warning("cash sweep failed: %s", _cs["log"])
    except Exception as e:
        log.warning("cash sweep exception: %s", e)
    # current short-term T-bill rate (^IRX) = live SGOV-yield proxy; refreshed ~daily
    try:
        import time as _t3
        cached, _ = store.cache_get("tbill_rate")
        if not cached or (_t3.time() - cached[0]) > 14400:   # refresh ^IRX every ~4h
            import yfinance as yf
            irx = yf.download("^IRX", period="5d", interval="1d", progress=False,
                              auto_adjust=True)
            if hasattr(irx.columns, "nlevels") and irx.columns.nlevels > 1:
                irx.columns = irx.columns.get_level_values(0)
            rate = float(irx["Close"].dropna().iloc[-1])
            store.cache_set("tbill_rate", [int(_t3.time()), rate])
            STATE["tbill_rate"] = rate
        else:
            STATE["tbill_rate"] = cached[1]
    except Exception as e:
        log.debug("tbill_rate fetch error: %s", e)
    # SPY benchmark: "am I beating the market" comparison. base_px is a ONE-TIME historical
    # lookup keyed to the account's own tracking-start date (base0_ts from equity_history) --
    # cached forever unless that start date itself changes (a fresh reset). cur_px refreshes
    # on the same ~4h cadence as tbill_rate (no need for anything faster -- a daily-signal
    # strategy doesn't need an intraday-fresh benchmark).
    try:
        hist, _ = store.cache_get("equity_history")
        hist = paper.with_inception(hist or [])
        if hist:
            import time as _t4
            base0_ts = hist[0][0]
            cached_spy, _ = store.cache_get("spy_benchmark")
            need_base = not cached_spy or cached_spy.get("base0_ts") != base0_ts
            need_cur = not cached_spy or (_t4.time() - cached_spy.get("cur_ts", 0)) > 14400
            if need_base or need_cur:
                import yfinance as yf
                import pandas as pd
                spy = yf.download("SPY", period="max", interval="1d", progress=False,
                                  auto_adjust=True)["Close"].dropna()
                if hasattr(spy, "columns"):
                    spy = spy.iloc[:, 0]
                # yfinance's daily index is tz-naive -- strip tz from base_dt too, else
                # pandas raises "Invalid comparison between dtype=datetime64 and datetime".
                base_dt = pd.Timestamp(dt.datetime.fromtimestamp(base0_ts, dt.timezone.utc)
                                        .replace(tzinfo=None))
                idx = spy.index.tz_localize(None) if spy.index.tz is not None else spy.index
                on_or_before = spy[idx <= base_dt]     # dates ascending -> last row = closest
                base_px = float(on_or_before.iloc[-1]) if need_base and len(on_or_before) \
                    else (cached_spy or {}).get("base_px")
                cur_px = float(spy.iloc[-1])
                if base_px:
                    store.cache_set("spy_benchmark", {"base0_ts": base0_ts, "base_px": base_px,
                                                       "cur_px": cur_px, "cur_ts": _t4.time()})
                    STATE["spy_benchmark"] = {"base_px": base_px, "cur_px": cur_px}
                # ADDED 2026-08-26: persist a WEEKLY-SAMPLED SPY close series alongside the
                # two-point benchmark, so the portfolio equity chart can overlay "SPY over
                # the same window" as a real line (not just a single % comparison stat).
                # The period=max download above already happened -- sampling it here is
                # ~free. ~1 point/5 trading days keeps 30y at ~1500 points.
                try:
                    step = max(1, len(spy) // 1500)
                    sampled = spy.iloc[::step]
                    series = [[int(pd.Timestamp(ix).timestamp()), round(float(px), 2)]
                              for ix, px in sampled.items() if pd.notna(px)]
                    if len(series) >= 10:
                        store.cache_set("spy_series", series)
                except Exception as e:
                    log.debug("spy_series sample error: %s", e)
            else:
                STATE["spy_benchmark"] = {"base_px": cached_spy["base_px"],
                                          "cur_px": cached_spy["cur_px"]}
    except Exception as e:
        log.debug("spy_benchmark fetch error: %s", e)
    # SGOV-value history for the dashboard chart (~10min cadence, same as equity --2026-10-03:
    # restored from one-point-per-day; see the EQUITY_SNAPSHOT_MIN_SEC block).
    # 2026-09-30: also store the SHARE count (3rd field) -- compute_today_pnl() needs it to
    # separate yield from a share sale (value delta alone can't: value = qty x price).
    try:
        sv = (STATE.get("cash_sweep") or {}).get("sgov_value_base")
        if sv is not None:
            import time as _t2
            sh, _ = store.cache_get("sgov_history")
            sh = sh or []
            now2 = int(_t2.time())
            # 2026-10-03: was one-point-per-UTC-day (2aabd62) -- see the
            # EQUITY_SNAPSHOT_MIN_SEC block. Restored to a real cadence throttle with
            # progressive decimation, so the SGOV yield line is no longer day-granular
            # while long history still fits the 3000-point budget.
            if _should_snapshot(sh[-1][0] if sh else None, now2):
                _qty = float((STATE.get("cash_sweep") or {}).get("sgov_qty") or 0.0)
                sh.append([now2, round(float(sv), 2), round(_qty, 4)] if _qty
                          else [now2, round(float(sv), 2)])
                store.cache_set("sgov_history", _thin_history(sh))
    except Exception as e:
        log.debug("sgov_history error: %s", e)
    # persist a portfolio snapshot so a fresh restart shows last-known stats (not empty).
    # GUARD: only save when we actually have account data -- never overwrite a good snapshot
    # with an empty one from a cycle where the broker connection wasn't ready yet.
    try:
        if STATE.get("account") and STATE["account"].get("NetLiquidation") is not None:
            import time as _t4
            store.cache_set("portfolio_snapshot", {
                "ts": int(_t4.time()),
                "account": STATE.get("account"), "positions": STATE.get("positions"),
                "cash_sweep": STATE.get("cash_sweep"), "fx_usd": STATE.get("fx_usd"),
                "tbill_rate": STATE.get("tbill_rate"),
                "spy_benchmark": STATE.get("spy_benchmark"),
                "broker_name": STATE.get("broker_name"),
                "broker_conn": STATE.get("broker_conn"),
                "untracked_positions": STATE.get("untracked_positions")})
    except Exception as e:
        log.debug("portfolio_snapshot save error: %s", e)
    # fingerprint-churn audit counters (see _fp_audit_tick) -- runs LAST so it
    # hashes the fully-refreshed scores/news/positions of this cycle.
    _fp_audit_tick()


def refresh_news() -> None:
    STATE["news"] = fetch_headlines()


def _reuse_allowed(env: str) -> bool:
    """Cross-instance scan reuse guard (pure, unit-tested): live -> paper ONLY,
    and only when explicitly enabled. Live never reads paper's views -- reverse
    flow is a safety boundary, not an optimization. Paper with the flag off
    behaves exactly as before this feature existed."""
    import os as _os
    return env == "paper" and _os.environ.get(board_scan.SHARED_SCAN_ENV_FLAG) == "1"


def _mirror_mode(env: str) -> bool:
    """PAPER_LLM_MODE=mirror (2026-10-02): paper is a demo of live and must never
    spend an LLM call. Pure, unit-tested; live is never mirrored (direction guard
    is the same one _reuse_allowed enforces)."""
    return board_scan.paper_llm_mode(env) == board_scan.PAPER_LLM_MODE_MIRROR


def _try_shared_reuse(market_fp: str, *, tolerate_fp_mismatch: bool = False,
                      max_age_min: float | None = None) -> tuple:
    """Paper-only: reuse live's last scan. Returns (BoardScan|None, age_min|None,
    model, provider, latency_ms, cache_file_exists). Never raises -- any
    problem means 'do your own scan' (or, in mirror mode, fall back).

    `max_age_min` defaults to the strict fingerprint window (SHARED_SCAN_MAX_AGE_MIN,
    30min) so the pre-mirror reuse path keeps its exact old semantics; mirror mode
    passes SHARED_SCAN_MIRROR_MAX_AGE_MIN explicitly.

    `tolerate_fp_mismatch` (mirror mode) drops the fingerprint-equality test.
    The test was designed to avoid showing paper a scan of a *different* board,
    but measured in production it never once matched -- paper and live keep
    slightly different position sets and refresh cadences, so their top-9
    hashes diverged on essentially every attempt and paper fell through to
    paying for its own call anyway (21d: 32 paper scans, 0 reuses). The
    universe is identical; only the ordering and the held positions differ, and
    a signal for an instrument paper doesn't hold is simply ignored downstream
    (place_from_state looks up state["llm"] by key)."""
    import time as _t
    _start = _t.perf_counter()
    try:
        age_cap = (board_scan.SHARED_SCAN_MAX_AGE_MIN if max_age_min is None
                   else max_age_min)
        payload, age_sec = shared_cache.read(shared_cache.SCAN_KEY, age_cap * 60)
        if not payload:
            # File missing or stale -- caller may try its own LLM call
            return None, None, "", "", 0, False
        cache_file_exists = True
        if not tolerate_fp_mismatch and payload.get("market_fp") != market_fp:
            # File exists but fingerprint doesn't match -- caller should NOT
            # fall through to run_board_scan() for paper (the mismatch is
            # just timing jitter in refresh_cheap() scores; live's scan is
            # still perfectly valid).
            return None, None, "", "", 0, cache_file_exists
        result = BoardScan.model_validate({
            "macro_note": payload.get("macro_note", ""),
            "signals": payload.get("signals", []),
        })
        if not result.signals:
            return None, None, "", "", 0, cache_file_exists
        latency_ms = int((_t.perf_counter() - _start) * 1000)
        return (result, age_sec / 60.0, payload.get("model", ""),
                payload.get("provider", ""), latency_ms, cache_file_exists)
    except Exception:
        return None, None, "", "", 0, False


def _shared_scan_ts() -> float | None:
    """Epoch seconds of live's shared scan, or None when there isn't a usable
    one. Read separately from _try_shared_reuse because the cadence gate needs
    the TIMESTAMP, not the parsed scan: in mirror mode the trigger for paper to
    re-read is "live published something newer than what I already applied", not
    paper's own fingerprint changing. Without this, paper's demo brain would sit
    on an old scan for hours whenever paper's own board happened to be quiet --
    the mirror would be stale for no reason. Never raises."""
    import time as _t
    try:
        payload, age_sec = shared_cache.read(
            shared_cache.SCAN_KEY, board_scan.SHARED_SCAN_MIRROR_MAX_AGE_MIN * 60)
        if not payload or not payload.get("signals"):
            return None
        return _t.time() - float(age_sec)
    except Exception:
        return None


def _cached_board_scan() -> tuple:
    """Mirror-mode fallback source: the last scan this instance applied, rebuilt
    from the `last_board_scan` snapshot store. Returns (BoardScan|None, age_min).
    Keeps the demo's brain (and its pending-trade pipeline) alive across a live
    instance that is mid-outage or simply hasn't scanned for hours, without
    inventing signals."""
    try:
        snap, _ = store.cache_get("last_board_scan")
    except Exception:
        return None, None
    if not isinstance(snap, dict) or not snap.get("signals"):
        return None, None
    try:
        result = BoardScan.model_validate({
            "macro_note": snap.get("macro_note", ""),
            "signals": snap["signals"],
        })
    except Exception:
        return None, None
    age_min = None
    try:
        _, ts_raw = store.cache_get("llm_scan_ts")
        if ts_raw:
            import time as _t
            age_min = max(0.0, (_t.time() - float(ts_raw)) / 60.0)
    except Exception:
        pass
    return (result if result.signals else None), age_min


def _position_keys() -> tuple:
    """Identity of open broker positions (instrument names where available).
    Best-effort fingerprint input: only membership matters, never values, so
    per-tick P&L movement doesn't churn the scan fingerprint."""
    try:
        keys = []
        for pid, p in (STATE.get("positions") or {}).items():
            if isinstance(p, dict):
                for f in ("instrument", "symbol", "key"):
                    if p.get(f):
                        keys.append(str(p[f]))
                        break
            else:
                keys.append(str(pid))
        return tuple(sorted(set(keys)))
    except Exception:
        return ()


# ---- LLM board-scan heartbeat ------------------------------------------------
# The health banner + info modal used to render STATE["last_llm"] ("LLM scan:
# never") -- an in-memory timestamp written ONLY on a successful fresh provider
# call, wiped on every restart, and untouched by skips/reuses/blocks. Under the
# skip-mostly cadence + frequent deploys it read "never" ~always while the
# pipeline was perfectly healthy. This derives the status from the DB-backed
# scan ledger instead, so it survives restarts and distinguishes fresh / reused
# / skipped / blocked / paused.
_HKT = dt.timezone(dt.timedelta(hours=8))


def _parse_scan_ts(v) -> dt.datetime | None:
    """Parse a scan timestamp into aware UTC. Handles the aware ISO written by
    journal._now(), the float epoch written to the llm_scan_ts cache, AND the
    naive container-local ISO written by store.cache_set (containers run UTC,
    so naive == UTC). None on anything unparseable -- never raises."""
    if v is None or v == "":
        return None
    try:
        if isinstance(v, bool):
            return None
        if isinstance(v, (int, float)):
            return dt.datetime.fromtimestamp(v, tz=dt.timezone.utc)
        d = dt.datetime.fromisoformat(str(v))
    except (ValueError, TypeError, OverflowError, OSError):
        return None
    if d.tzinfo is None:
        d = d.replace(tzinfo=dt.timezone.utc)
    return d.astimezone(dt.timezone.utc)


def _short_age(secs: float | None) -> str:
    """Compact age for the banner: 45s / 12m / 3h / 2d / ?."""
    if secs is None or secs < 0:
        return "?"
    if secs < 60:
        return f"{secs:.0f}s"
    if secs < 3600:
        return f"{secs / 60:.0f}m"
    if secs < 86400:
        return f"{secs / 3600:.0f}h"
    return f"{secs / 86400:.0f}d"


def _hkt_short(d: dt.datetime | None) -> str | None:
    if d is None:
        return None
    return d.astimezone(_HKT).strftime("%a %H:%M")


def _is_reuse_reason(row: dict | None) -> bool:
    """True for a scan_metrics row that SERVED a scan this instance didn't pay
    for. Reuse rows are written with skipped=1 and zero tokens, so the reason
    text is the only thing distinguishing them from ordinary cadence skips.

    Two sources exist since PAPER_LLM_MODE=mirror (2026-10-02): live's shared
    scan ("reused live scan ...") and, when live has nothing fresh, this
    instance's own last applied snapshot ("reused last scan ..."). Both are
    usable brains, so both must classify as 'reused' rather than 'skipped' --
    hence one helper instead of the literal repeated at five call sites."""
    if not isinstance(row, dict):
        return False
    return str(row.get("reason") or "").startswith("reused ")


def _classify_scan_row(row: dict | None) -> str | None:
    """fresh | reused | skipped | None. Reuse rows are written with skipped=1
    and zero tokens, so the reason text is checked FIRST -- a plain skipped flag
    alone would misclassify them."""
    if not isinstance(row, dict):
        return None
    if _is_reuse_reason(row):
        return "reused"
    if row.get("skipped"):
        return "skipped"
    return "fresh"


def llm_scan_status(*, now, latest, latest_usable, board_scan_ts,
                    backoff_until_iso, last_status, market_open) -> dict:
    """Pure heartbeat summary for the board-scan pipeline (no I/O -- unit-
    testable). Inputs are plain values; see get_llm_scan_status() for the
    reader. Returns a dict with preformatted display strings so app.py stays
    a thin renderer:
      state: fresh|reused|skipped|blocked|paused|cached|never (headline)
      stale: brain older than SCAN_MAX_IDLE_MIN while the market is open
      brain_age_s / brain_source (fresh|shared|cache) / brain_age_txt
      attempt / attempt_age_s / attempt_age_txt (latest ledger row's outcome)
      reason (short human cause), retry_hkt, next_check
      n_signals / tok_in / tok_out / latency_ms / agreement (brain's own)
      brain_line / attempt_line / caption / tooltip (ready-to-render text)
    `now` may be naive (assumed UTC) or aware. `market_open` True/False/None
    (None = unknown -- never flags stale on unknown)."""
    last_status = last_status or ""
    if now is None:
        now = dt.datetime.now(dt.timezone.utc)
    if now.tzinfo is None:
        now = now.replace(tzinfo=dt.timezone.utc)

    backoff_until = _parse_scan_ts(backoff_until_iso)
    blocked = backoff_until is not None and now < backoff_until

    attempt_kind = _classify_scan_row(latest)
    attempt_ts = _parse_scan_ts((latest or {}).get("ts") if isinstance(latest, dict) else None)
    if attempt_kind in ("fresh", "reused", "skipped") and attempt_ts is None:
        attempt_kind = None    # flags claim an outcome but the timestamp is corrupt --
        # without an age the headline would read "fresh ?" (worse than honest "never")
    attempt_age = (now - attempt_ts).total_seconds() if attempt_ts else None

    brain_ts, brain_source, brain_row = None, None, None
    if isinstance(latest_usable, dict) and _classify_scan_row(latest_usable) != "skipped":
        brain_ts = _parse_scan_ts(latest_usable.get("ts"))
        if brain_ts is not None:
            brain_source = "shared" if _classify_scan_row(latest_usable) == "reused" else "fresh"
            brain_row = latest_usable
    if brain_ts is None and board_scan_ts:
        brain_ts = _parse_scan_ts(board_scan_ts)
        if brain_ts is not None:
            brain_source = "cache"
    brain_age = (now - brain_ts).total_seconds() if brain_ts else None
    brain_age_txt = _short_age(brain_age)

    hay = f"{last_status} {((latest or {}).get('reason') if isinstance(latest, dict) else '') or ''}"
    if blocked:
        state, attempt = "blocked", "blocked"
        if "7-day" in hay or "7天" in hay:
            reason = "7-day free-points window exhausted"
        elif "budget guard" in last_status:
            reason = "budget guard"
        else:
            reason = "provider backoff"
        retry_hkt = _hkt_short(backoff_until)
        next_check = f"retry ~{retry_hkt} HKT" if retry_hkt else None
        attempt_age_disp = None
    elif "budget guard" in last_status:
        # run_board_scan's budget block writes no metrics row -- last_status is
        # the only record, and it is always from the most recent refresh_llm run.
        state, attempt = "blocked", "blocked"
        reason = "budget guard"
        retry_hkt, next_check, attempt_age_disp = None, "when quota frees", None
    elif "auto-pause" in last_status:
        state, attempt = "paused", "paused"
        reason = "market closed (auto-pause)"
        retry_hkt, next_check, attempt_age_disp = None, "at market open", None
    elif attempt_kind:
        state, attempt = attempt_kind, attempt_kind
        reason = str((latest or {}).get("reason") or "ok")[:64]
        retry_hkt, next_check, attempt_age_disp = None, None, attempt_age
        if attempt_kind == "skipped":
            next_check = "on signal delta or 2h idle"
    elif brain_ts is not None:
        state, attempt = "cached", "none"
        reason = "restored pre-restart scan"
        retry_hkt, next_check, attempt_age_disp = None, None, None
    else:
        state, attempt = "never", "none"
        reason = "no scan yet"
        retry_hkt, next_check, attempt_age_disp = None, None, None

    stale = bool(brain_ts is not None and brain_age is not None
                 and brain_age >= board_scan.SCAN_MAX_IDLE_MIN * 60
                 and market_open is True)

    n = (brain_row or {}).get("n_signals")
    tok_in = (brain_row or {}).get("input_tokens")
    tok_out = (brain_row or {}).get("output_tokens")
    lat = (brain_row or {}).get("latency_ms")
    agree = (brain_row or {}).get("agreement")
    agree_txt = f"{agree:.0%}" if isinstance(agree, (int, float)) else "n/a"
    tok_txt = ("0 tok (shared)" if brain_source == "shared"
               else (f"{(tok_in or 0) + (tok_out or 0):,} tok" if brain_row else "n/a"))

    src_label = {"fresh": "fresh scan", "shared": "shared scan", "cache": "cached scan"}.get(
        brain_source or "", "no scan")
    if state == "fresh":
        brain_line = f"Brain: fresh {brain_age_txt} ago · {n or '?'} signals · {agree_txt} agree"
        caption = f"from fresh scan {brain_age_txt} ago · {n or '?'} signals · {agree_txt} agree"
    elif state == "reused":
        brain_line = f"Brain: shared {brain_age_txt} ago · {reason}"
        caption = f"{reason} · served {brain_age_txt} ago"
    elif state == "skipped":
        brain_line = (f"Brain: {src_label} {brain_age_txt} ago · "
                      f"checked {_short_age(attempt_age_disp)} ago ({reason})")
        caption = (f"no change since {src_label} {brain_age_txt} ago · "
                   f"rechecked {_short_age(attempt_age_disp)} ago")
    elif state == "blocked":
        brain_line = f"Brain: {src_label} {brain_age_txt} ago · BLOCKED ({reason})"
        caption = f"brain {brain_age_txt} old ({brain_source or '?'}) · {reason}"
    elif state == "paused":
        brain_line = f"Brain: {src_label} {brain_age_txt} ago · paused (market closed)"
        caption = f"brain {brain_age_txt} old ({brain_source or '?'}) · paused"
    elif state == "cached":
        brain_line = f"Brain: cached scan {brain_age_txt} ago (pre-restart)"
        caption = f"cached scan {brain_age_txt} ago (pre-restart)"
    else:
        brain_line = "Brain: no scan yet"
        caption = ""

    attempt_age_txt = _short_age(attempt_age_disp)
    if attempt in ("fresh", "reused", "skipped"):
        attempt_line = (f"Last attempt: {attempt} {attempt_age_txt} ago — {reason}"
                        + (f" · {tok_txt}" if attempt != "skipped" else "")
                        + (f" · {lat}ms" if isinstance(lat, (int, float)) and attempt == "fresh" else ""))
    elif attempt == "blocked":
        attempt_line = f"Last attempt: blocked — {reason}" + (f" · {next_check}" if next_check else "")
    elif attempt == "paused":
        attempt_line = "Last attempt: paused — market closed"
    else:
        attempt_line = f"Last attempt: {reason}"

    tip = (f"Brain ({brain_source or 'none'}) {_hkt_short(brain_ts) or '?'} HKT · "
           f"last attempt: {attempt} {_hkt_short(attempt_ts) if attempt_ts and attempt_age_disp is not None else ''}".rstrip()
           + f" — {reason}" + (f" · {tok_txt}" if brain_row else "")
           + (f" · next: {next_check}" if next_check else ""))
    return {"state": state, "stale": stale,
            "brain_age_s": brain_age, "brain_source": brain_source,
            "brain_age_txt": brain_age_txt,
            "attempt": attempt, "attempt_age_s": attempt_age_disp,
            "attempt_age_txt": attempt_age_txt,
            "reason": reason, "retry_hkt": retry_hkt, "next_check": next_check,
            "n_signals": n, "tok_in": tok_in, "tok_out": tok_out,
            "latency_ms": lat, "agreement": agree,
            "brain_line": brain_line, "attempt_line": attempt_line,
            "caption": caption, "tooltip": tip}


def get_llm_scan_status() -> dict:
    """I/O wrapper around llm_scan_status(): reads the scan ledger (newest +
    newest-usable rows), the last_board_scan cache ts, the rate-limit backoff
    and market-hours, then returns the pure summary. Each source is guarded
    individually so one failure degrades to 'never', never an exception."""
    try:
        rows = journal.scan_metrics_history(limit=20)
    except Exception:
        rows = []
    rows = [r for r in rows if isinstance(r, dict)]
    latest = rows[0] if rows else None
    latest_usable = next(
        (r for r in rows
         if not r.get("skipped") or _is_reuse_reason(r)),
        None)
    try:
        _, board_ts = store.cache_get("last_board_scan")
    except Exception:
        board_ts = None
    try:
        backoff = board_scan._rate_limited_until()
    except Exception:
        backoff = None
    try:
        from dashboard.core.market_calendar import us_lse_market_open
        market_open: bool | None = bool(us_lse_market_open())
    except Exception:
        market_open = None
    return llm_scan_status(
        now=dt.datetime.now(dt.timezone.utc),
        latest=latest, latest_usable=latest_usable, board_scan_ts=board_ts,
        backoff_until_iso=backoff, last_status=STATE.get("last_status") or "",
        market_open=market_open)


def get_llm_today_totals() -> dict:
    """Today's scan activity from the local ledger (UTC day): attempts, usable
    scans served, tokens and cost. Modal-only (500-row scan on user click)."""
    out = {"attempts": 0, "scans": 0, "input_tokens": 0, "output_tokens": 0, "cost_usd": 0.0}
    try:
        rows = journal.scan_metrics_history(limit=500)
    except Exception:
        return out
    today = dt.datetime.now(dt.timezone.utc).date()
    for r in rows:
        if not isinstance(r, dict):
            continue
        d = _parse_scan_ts(r.get("ts"))
        if d is None or d.date() != today:
            continue
        out["attempts"] += 1
        if not r.get("skipped") or _is_reuse_reason(r):
            out["scans"] += 1
        out["input_tokens"] += int(r.get("input_tokens") or 0)
        out["output_tokens"] += int(r.get("output_tokens") or 0)
        try:
            out["cost_usd"] += float(r.get("cost_usd") or 0.0)
        except (TypeError, ValueError):
            pass
    return out


def maybe_alert_scan_stale() -> None:
    """Yellow notable_event when the brain is stale in market hours (older than
    the 2h max-idle cadence). Fixed kind+symbol => one stable dedupe key (one
    incident row with a xN counter), not one row per tick as the age climbs.
    Warning tier => local log only, no push. Never raises."""
    try:
        st = get_llm_scan_status()
    except Exception:
        return
    if not st.get("stale"):
        return
    brain_h = (st.get("brain_age_s") or 0) / 3600
    src = st.get("brain_source") or "?"
    try:
        notable_events.record(
            "LLM board scan stale in market hours -- brain "
            f"{brain_h:.1f}h old ({src}, max idle 2h)",
            level="warning", kind="board-scan", symbol="BRAIN")
    except Exception:
        pass


def refresh_llm(cap: int | None = None, force: bool = False) -> str:
    """Run the batched board scan if budget allows. Returns a status string.

    `force` (manual refresh) bypasses the fingerprint cadence gate -- an
    explicit user click is always honoured, budget permitting.
    """
    cap = cap or STATE["cap"]
    # Every entry (T1 backoff exit, cadence skip, actual scan) marks an ATTEMPT so the
    # _tick() llm_min gate throttles refresh_llm() itself. Previously only SUCCESS set
    # STATE["last_llm"], so during a provider outage the gate passed every tick (~35s),
    # and each tick journal+logged a skip row -- measured 969 identical rows in 24h on
    # live during the 2026-09-25..28 chatanywhere outage.
    STATE["last_llm_attempt"] = _now()
    # T1: backoff-aware early exit -- if the provider is known-down (rate-limited
    # or 7-day points exhausted), skip ALL work (fingerprint hashing, metrics
    # logging, shared-cache reads) instead of falling through to run_board_scan()
    # which would just return the same backoff message.  force=True (manual
    # refresh) bypasses this too, same as the cadence gate below.
    # 2026-09-28: reads _rate_limited_until() (LOCAL + SHARED) instead of the local
    # cache alone -- live's own backoff can be NULL while paper's shared backoff is
    # armed; local-only checking made live do the full fingerprint/rank work before
    # discovering the shared backoff inside run_board_scan().
    if not force:
        try:
            backoff_raw = board_scan._rate_limited_until()
        except Exception:
            backoff_raw = None
        if backoff_raw:
            import datetime as _dt
            try:
                bo_dt = _dt.datetime.fromisoformat(backoff_raw)
                if bo_dt.tzinfo is None:
                    bo_dt = bo_dt.replace(tzinfo=_dt.timezone.utc)
                if _dt.datetime.now(_dt.timezone.utc) < bo_dt:
                    status = f"provider unavailable -- backing off until {backoff_raw[:16]}"
                    STATE["last_status"] = status
                    log.info("LLM board scan: %s", status)
                    return status
            except ValueError:
                pass  # malformed -- proceed normally
    scores = list(STATE["scores"].values())
    if not scores:
        return "no data yet -- run a cheap refresh first"
    ranked = rank(scores)
    # ADDED 2026-09-16 (token optimization, tiers B+C): the scan prompt is a
    # pure function of (ranked signals, headlines, open positions) -- an
    # unchanged fingerprint means the LLM would re-read identical facts, so
    # skip the call and reuse the last scan. A CHANGED fingerprint is the
    # event-driven trigger (debounced to >=30min between scans); an unchanged
    # one still forces a fresh read at least every 8h. Every outcome -- scan,
    # budget-block, or skip -- writes one scan_metrics row (the local ledger
    # for tok/call, calls/day, cost/day, agreement rate).
    import time as _t
    now_ts = _t.time()
    env = usage_log._resolve_environment()
    mirror_mode = _mirror_mode(env)   # paper is a demo: never call the LLM at all
    fp = board_scan.scan_fingerprint(ranked, STATE.get("news") or [], _position_keys())
    sfp = board_scan.score_fingerprint(ranked, _position_keys())
    last_fp, _ = store.cache_get("llm_scan_fingerprint")
    last_sfp, _ = store.cache_get("llm_score_fingerprint")
    last_scan_raw, _ = store.cache_get("llm_scan_ts")
    # T5: attempt timestamp -- updated on EVERY call to run_board_scan() (success
    # or failure), not just success.  This lets should_scan() debounce failed
    # attempts too, preventing the retry-storm pattern where fingerprint changes
    # on every tick bypass the debounce because last_scan_ts (success-only) is stale.
    last_attempt_raw, _ = store.cache_get("llm_scan_attempt_ts")
    try:
        last_scan_ts = float(last_scan_raw) if last_scan_raw else None
    except (TypeError, ValueError):
        last_scan_ts = None
    try:
        last_attempt_ts = float(last_attempt_raw) if last_attempt_raw else None
    except (TypeError, ValueError):
        last_attempt_ts = None
    # Use the MORE RECENT of success and attempt timestamps for debounce.
    effective_last_ts = last_scan_ts
    if last_attempt_ts and (effective_last_ts is None or last_attempt_ts > effective_last_ts):
        effective_last_ts = last_attempt_ts
    if not force:
        proceed, reason = board_scan.should_scan(fp, last_fp, effective_last_ts, now_ts,
                                                  score_only_fp=sfp,
                                                  last_score_only_fp=last_sfp)
        # MIRROR MODE (2026-10-02): the cadence question is not "did MY board
        # change" but "has live published something I haven't applied". Re-reading
        # is free (no LLM call), so the gate only has to stop us re-applying the
        # SAME scan every tick -- which is what the 30min debounce below gives,
        # mirroring live's own scan cadence without ever spending a call.
        if not proceed and mirror_mode:
            shared_ts = _shared_scan_ts()
            if shared_ts is not None and (last_scan_ts is None or shared_ts > last_scan_ts):
                proceed, reason = True, "live published a newer scan"
        if not proceed:
            status = f"skipped ({reason}) -- reusing last scan"
            STATE["last_status"] = status
            # TRANSITION-ONLY skip journaling (2026-09-29). refresh_llm() evaluates
            # ~48x/day per instance (llm_min gate), but the reason holds "no signal
            # delta" for hours -- one row per evaluation is exactly the flooding
            # shape the gate was added to kill (measured 969 rows/24h on live).
            # Journal only when the reason CHANGES (plus the first skip after each
            # success/restart), so the funnel keeps its boundaries at ~10 rows/day.
            # fp_audit (refresh_cheap, ~1/min) covers churn between these rows.
            if reason != STATE.get("_last_skip_reason"):
                try:
                    journal.record_scan_metrics(
                        environment=env, kind="board_scan",
                        n_signals=len(STATE.get("llm") or {}), agreement=None,
                        input_tokens=0, output_tokens=0, cost_usd=0.0, latency_ms=0,
                        skipped=True, reason=reason)
                except Exception as e:
                    log.warning("journal: could not record scan skip: %s", e)
            STATE["_last_skip_reason"] = reason
            log.info("LLM board scan: %s", status)
            maybe_alert_scan_stale()
            return status
    # ADDED 2026-09-17 (cross-instance sharing): paper reuses live's scan when
    # its own board fingerprints identically -- one LLM call serves both
    # instances. force=True (manual refresh) always takes the fresh path.
    market_fp = board_scan.scan_fingerprint(ranked, STATE.get("news") or [], ())
    reuse_info = None  # (age_min, model, provider, latency_ms) when serving shared
    mirrored = False  # actually served a scan this instance didn't pay for
    reuse_label = "reused live scan"   # reason prefix; see _is_reuse_reason
    if mirror_mode:
        # PAPER_LLM_MODE=mirror: never call the LLM on paper, whatever force says
        # (force only means "re-read live's scan now"). Three-tier source, in
        # order: live's shared scan -> our own last applied scan -> nothing
        # (deterministic-only signals, which evaluate_signal already handles).
        shared_result, age_min, shared_model, shared_provider, shared_ms, cache_hit = \
            _try_shared_reuse(market_fp, tolerate_fp_mismatch=True,
                              max_age_min=board_scan.SHARED_SCAN_MIRROR_MAX_AGE_MIN)
        source = "live"
        if shared_result is None:
            shared_result, cached_age = _cached_board_scan()
            age_min, shared_model, shared_provider = cached_age, "", ""
            source = "cache"
        if shared_result is not None:
            result = shared_result
            mirrored = True
            # age_min is None when the cached snapshot has no readable timestamp
            # (corrupt cache value) -- report it as unknown rather than crashing
            # the format string, which would take out the whole refresh.
            age_txt = "?" if age_min is None else f"{age_min:.0f}"
            reuse_info = (age_min, shared_model or "unknown",
                          shared_provider or "shared", shared_ms or 0)
            reuse_label = ("reused live scan" if source == "live"
                           else "reused last scan")
            status = f"{reuse_label} ({age_txt}min old)"
        elif cache_hit:
            # live's file exists but is older than the mirror window or carries no
            # usable signals. Deliberately still no call: place_from_state() still
            # runs below off the deterministic signals, so pending trades keep
            # being placed/mirrored instead of the whole demo stalling.
            result, status = None, "live scan stale -- deterministic signals only (mirror mode)"
        else:
            result, status = None, "no live scan available -- deterministic signals only (mirror mode)"
    elif not force and _reuse_allowed(env):
        shared_result, age_min, shared_model, shared_provider, shared_ms, cache_hit = \
            _try_shared_reuse(market_fp)
        if shared_result is not None:
            result = shared_result
            status = f"reused live scan ({age_min:.0f}min old)"
            reuse_info = (age_min, shared_model, shared_provider, shared_ms)
        elif cache_hit:
            # Shared cache file exists but fingerprint mismatched -- live's
            # scan is still valid, the mismatch is just timing jitter in
            # scores/headlines.  Paper must NOT fall through to its own
            # run_board_scan() here: it would hit the shared chatanywhere key,
            # get rate-limited, and set a local backoff that blocks ALL future
            # attempts (the 2026-09-18 paper-stuck bug).
            result, status = None, "shared cache fingerprint mismatch (live scan valid, skipped)"
        else:
            # Shared cache missing/stale -- paper can try its own LLM call
            result, status = run_board_scan(ranked, STATE["news"], cap=cap)
    else:
        result, status = run_board_scan(ranked, STATE["news"], cap=cap)
    # T5: record attempt timestamp on EVERY call (success or failure) so
    # should_scan() debounces failed attempts too.
    try:
        store.cache_set("llm_scan_attempt_ts", now_ts)
    except Exception:
        pass
    if result is not None:
        STATE["llm"] = {s.key: s for s in result.signals}
        STATE["macro_note"] = result.macro_note
        STATE["last_llm"] = _now()
        # a scan is a boundary: the next skip (whatever its reason) journals again
        STATE["_last_skip_reason"] = None
        try:
            store.cache_set("llm_scan_fingerprint", fp)
            store.cache_set("llm_score_fingerprint", sfp)
            store.cache_set("llm_scan_ts", now_ts)
        except Exception as e:
            log.warning("could not persist scan fingerprint: %s", e)
        # append the FULL scan to the audit journal (the cache only keeps the
        # latest; this preserves the whole history for retrospective)
        try:
            journal.record_scan(result, STATE["scores"])
        except Exception as e:
            log.warning("journal: could not record board scan: %s", e)
        # per-scan token/cost/agreement metrics (local ledger -- queryable even
        # when the shared Supabase ledger is unreachable)
        try:
            agreement = journal.gate_agreement(result, STATE["scores"])
            if reuse_info is not None:
                # Served from live's scan: zero tokens, but still one metrics
                # row (reuse rate) plus a zero-token ledger row so the shared
                # dashboard can count reuses without polluting tok/call avgs.
                age_min, shared_model, shared_provider, shared_ms = reuse_info
                journal.record_scan_metrics(
                    environment=env, kind="board_scan", n_signals=len(result.signals),
                    agreement=agreement, input_tokens=0, output_tokens=0,
                    cost_usd=0.0, latency_ms=shared_ms,
                    skipped=True,
                    reason=f"{reuse_label} "
                           f"{'?' if age_min is None else f'{age_min:.0f}'}min old")
                try:
                    usage_log.log_usage(
                        kind="board_scan_reuse", model=shared_model or "unknown",
                        input_tokens=0, output_tokens=0, latency_ms=shared_ms,
                        provider=shared_provider or "shared")
                except Exception:
                    pass                       # ledger is best-effort only
                log.info("LLM board scan: %s (shared, model %s, agreement %s)",
                         status, shared_model or "?",
                         f"{agreement:.0%}" if agreement is not None else "n/a")
            else:
                tel = dict(board_scan.LAST_SCAN_TELEMETRY)
                journal.record_scan_metrics(
                    environment=env, kind="board_scan", n_signals=len(result.signals),
                    agreement=agreement,
                    input_tokens=tel.get("input_tokens", 0),
                    output_tokens=tel.get("output_tokens", 0),
                    cost_usd=usage_log.estimate_cost(
                        tel.get("model") or "gpt-5-mini",
                        tel.get("input_tokens", 0), tel.get("output_tokens", 0)),
                    latency_ms=tel.get("latency_ms", 0),
                    skipped=False, reason=status)
                log.info("LLM board scan: %s (tok %d in/%d out, model %s, agreement %s, "
                         "calls today %d/%d)",
                         status, tel.get("input_tokens", 0), tel.get("output_tokens", 0),
                         tel.get("model", "?"),
                         f"{agreement:.0%}" if agreement is not None else "n/a",
                         store.calls_today(), cap)
        except Exception as e:
            log.warning("journal: could not record scan metrics: %s", e)
        # cache a lightweight snapshot so a restart shows something immediately
        store.cache_set("last_board_scan", {
            "macro_note": result.macro_note,
            "signals": [s.model_dump() for s in result.signals],
        })
        # turn the fresh signals into forward paper trades (both SL/TP methods)
        try:
            STATE["paper_logs"] = paper.place_from_state(STATE)
        except Exception as e:
            STATE["paper_logs"] = [f"placement error: {e}"]
        # mirror new live-variant trades to the MT5 DEMO account (real fills);
        # executor refuses to act unless the account is broker-flagged demo
        try:
            STATE["executor_logs"] = broker.mirror_new()
        except Exception as e:
            STATE["executor_logs"] = [f"executor error: {e}"]
            log.exception("executor mirror error: %s", e)
    elif mirrored or mirror_mode:
        # MIRROR MODE with no scan source at all (live's shared file stale AND no
        # local snapshot). Deliberately still run placement + mirroring: those
        # two calls are what create and fund PENDING paper trades, and in mirror
        # mode no fresh scan is ever coming to trigger them from the block above.
        # evaluate_signal() has always supported llm_sig=None (action falls back
        # to the deterministic score.signal), so the demo keeps trading on the
        # same deterministic gates it uses for every other non-LLM path. No
        # fingerprint/ts is written, so should_scan() keeps treating this as "no
        # scan yet" and the cadence gate stays honest.
        try:
            STATE["paper_logs"] = paper.place_from_state(STATE)
        except Exception as e:
            STATE["paper_logs"] = [f"placement error: {e}"]
        try:
            STATE["executor_logs"] = broker.mirror_new()
        except Exception as e:
            STATE["executor_logs"] = [f"executor error: {e}"]
            log.exception("executor mirror error (mirror mode): %s", e)
        log.info("LLM board scan: %s -- placement ran on deterministic signals only", status)
    STATE["last_status"] = status
    STATE["calls_today"] = store.calls_today()
    try:
        shared = usage_log.fetch_shared_usage_today()
        STATE["shared_calls_today"] = shared["calls"]
        STATE["shared_calls_by_project"] = shared["calls_by_project"]
    except Exception as e:
        log.warning("shared usage fetch failed: %s", e)
    if result is None:
        log.info("LLM board scan: %s (calls today %d/%d)", status, STATE["calls_today"], cap)
    maybe_alert_scan_stale()
    return status


def heal_series(hist: list, lo: float = 0.5, hi: float = 2.0) -> tuple[list, list]:
    """PURE function (no I/O -- unit-testable in isolation): given a [[ts, val, ccy], ...]
    series, return (cleaned, removed). Detects a run of consecutive points that deviates
    outside [lo, hi] x the last known-good value (or hits <=0) AND is later bracketed by a
    clean return to that same normal level -- exactly the shape of the 2026-07-10 incident (and
    the earlier 'stray 40' one). DELIBERATELY conservative: a run that ISN'T yet bracketed by a
    return to normal (still ongoing / unconfirmed, e.g. sitting at the end of the series) is
    left untouched -- this can never delete a genuine ongoing change, only already-resolved
    glitches. See test_service.py for the scenarios this is checked against."""
    cleaned: list = []
    removed: list = []
    i, n = 0, len(hist)
    while i < n:
        prev_good = cleaned[-1][1] if cleaned else None
        v = hist[i][1]
        if prev_good and prev_good > 0 and (v <= 0 or not (lo <= v / prev_good <= hi)):
            j = i
            while j < n and (hist[j][1] <= 0 or not (lo <= hist[j][1] / prev_good <= hi)):
                j += 1
            if j < n and lo <= hist[j][1] / prev_good <= hi:
                removed.extend(hist[i:j])             # bracketed by a return to normal -> drop
                i = j
                continue
            # NOT bracketed (run extends to the end of history, unconfirmed) -- leave it;
            # the confirm-then-accept guard governs whether it's real, not this audit
        cleaned.append(hist[i])
        i += 1
    return cleaned, removed


def _self_heal_equity_history() -> None:
    """I/O wrapper around heal_series(): loads equity_history, heals it, saves back if
    anything changed. This is a RETROACTIVE audit, complementary to the confirm-then-accept
    guard in refresh_cheap() (which stops NEW bad points from being WRITTEN going forward) --
    this catches anything already sitting in stored history, whether from before that guard
    existed (2026-07-10's 45-point cleanup, done manually, was exactly this pattern) or from
    some future bug the guard doesn't cover. Runs on every page load (restore_cache()),
    throttled to once per ~10min so rapid page refreshes don't re-scan the whole series
    repeatedly."""
    import time as _time
    last_scan, _ = store.cache_get("equity_healed_ts")
    now_s = _time.time()
    if last_scan and now_s - last_scan < 600:
        return
    hist, _ = store.cache_get("equity_history")
    if hist and len(hist) >= 3:
        cleaned, removed = heal_series(hist)
        if removed:
            store.cache_set("equity_history", cleaned)
            log.warning("equity_history: self-heal removed %d anomalous point(s), e.g. %s",
                        len(removed), removed[0])
    store.cache_set("equity_healed_ts", now_s)


def restore_cache() -> None:
    """Load the last board scan + portfolio snapshot from disk on startup (no broker
    call) so the dashboard shows last-known stats immediately instead of an empty section."""
    try:
        _self_heal_equity_history()
    except Exception as e:                              # noqa: BLE001
        log.debug("equity self-heal error: %s", e)
    data, ts = store.cache_get("last_board_scan")
    if data:
        STATE["macro_note"] = data.get("macro_note", "")
        STATE["llm"] = {s["key"]: InstrumentSignal(**s) for s in data.get("signals", [])}
        STATE["last_status"] = f"restored cached scan from {ts}"
    # LLM heartbeat backfill (2026-09-17): STATE["last_llm"] is in-memory only --
    # without this it resets to None on every deploy, pinning the banner at
    # "never" AND making _tick() fire refresh_llm every 30s until the first fresh
    # success. Restore from the newest usable scan_metrics row (the DB survives
    # restarts), falling back to the persisted llm_scan_ts / last_board_scan ts.
    # Naive datetimes match STATE's existing convention (service._now()).
    if STATE.get("last_llm") is None:
        try:
            _rows = journal.scan_metrics_history(limit=20)
            _usable = next(
                (r for r in _rows if isinstance(r, dict)
                 and (not r.get("skipped") or _is_reuse_reason(r))),
                None)
            _ts = (_usable or {}).get("ts")
            if _ts is None:
                _ts, _ = store.cache_get("llm_scan_ts")
            if _ts is None and data:
                _ts = ts
            _d = _parse_scan_ts(_ts)
            if _d is not None:
                STATE["last_llm"] = _d.replace(tzinfo=None)
        except Exception as e:                            # noqa: BLE001
            log.debug("last_llm backfill error: %s", e)
    # portfolio snapshot: only fill keys the live refresh hasn't populated yet
    snap, _sts = store.cache_get("portfolio_snapshot")
    if snap:
        for k in ("account", "cash_sweep", "fx_usd", "tbill_rate", "spy_benchmark",
                  "broker_name", "broker_conn", "untracked_positions"):
            if snap.get(k) is not None and not STATE.get(k):
                STATE[k] = snap[k]
        pos = snap.get("positions")
        if pos and not STATE.get("positions"):
            STATE["positions"] = {int(k): v for k, v in pos.items()}   # JSON str keys -> int
        if STATE.get("last_cheap") is None and snap.get("ts"):
            STATE["portfolio_ts"] = snap["ts"]                         # data-as-of for the UI
        # F3 2026-08-26: restored account data is CACHE -- stamp it with the snapshot's age
        # so /status can tell "live broker read" from "restored last-known" apart.
        if snap.get("ts") and not STATE.get("acct_ts"):
            STATE["acct_ts"] = int(snap["ts"])
