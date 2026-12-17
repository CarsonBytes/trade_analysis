"""C1 (RETRO_2FA_TRADES_2026-12-17 §9): bar-based trade resolution uses COMPLETED daily bars only
and ignores implausible highs / lows.

Measured reason: 5 of 53 bar-resolved outcomes in the PAPER and LIVE journals were stop-outs that
the corrected Yahoo bars do not show -- all on CSPX.L / EIMI.L, at least two of them recorded
before the London market had opened that day. CSPX.L also carries 48 bad daily highs a year.
No network: synthetic bars only.
Run:  uv run python -m dashboard.tests.test_resolution_bars
"""
from __future__ import annotations

from dashboard.tests import hermetic  # noqa: F401  (before any app module)

import os
from unittest import mock

import numpy as np
import pandas as pd

_fails = []


def check(name, got, want):
    ok = got == want
    print(f"  {'PASS' if ok else 'FAIL'}  {name}: got {got!r} want {want!r}")
    if not ok:
        _fails.append(name)
    assert ok, f"{name}: got {got!r} want {want!r}"


def _daily(n=90, start="2026-06-01", px=830.0, step=0.004, seed=3):
    """Business-day bars with ~0.4% daily moves and small honest wicks."""
    rng = np.random.default_rng(seed)
    close = px * np.exp(np.cumsum(rng.normal(0, step, n)))
    op = np.r_[px, close[:-1]] * (1 + rng.normal(0, 0.001, n))
    hi = np.maximum(op, close) * 1.002
    lo = np.minimum(op, close) * 0.998
    idx = pd.bdate_range(start, periods=n)
    return pd.DataFrame({"open": op, "high": hi, "low": lo, "close": close}, index=idx)


def test_day_close_boundaries():
    from dashboard.data.providers import day_close_utc
    check("US day 2026-11-18 -> 16:00 ET = 21:00 UTC (EST)",
          str(day_close_utc("2026-11-18")), "2026-11-18 21:00:00+00:00")
    check("US summer day 2026-07-15 -> 16:00 EDT = 20:00 UTC",
          str(day_close_utc("2026-07-15")), "2026-07-15 20:00:00+00:00")
    check("LSE day 2026-09-23 -> 16:30 London (BST) = 15:30 UTC",
          str(day_close_utc("2026-09-23", "LSEETF")), "2026-09-23 15:30:00+00:00")
    check("LSE winter day -> 16:30 UTC",
          str(day_close_utc("2026-12-17", "LSEETF")), "2026-12-17 16:30:00+00:00")
    check("a tz-aware UTC-midnight label is the same day",
          str(day_close_utc(pd.Timestamp("2026-09-23", tz="UTC"), "LSEETF")), "2026-09-23 15:30:00+00:00")


def test_only_completed_days_are_kept():
    from dashboard.data.providers import sane_daily_bars
    b = _daily(30, start="2026-08-13")             # last bar = Wed 2026-09-23
    check("fixture ends on 2026-09-23", str(b.index[-1])[:10], "2026-09-23")
    pre_open = sane_daily_bars(b, now="2026-09-23 06:50", exchange="LSEETF")
    check("06:50 UTC, before the London open -> today's bar is dropped", str(pre_open.index[-1])[:10], "2026-09-22")
    at_close = sane_daily_bars(b, now="2026-09-23 15:45", exchange="LSEETF")
    check("15 min after the close -> still inside the grace, dropped", str(at_close.index[-1])[:10], "2026-09-22")
    done = sane_daily_bars(b, now="2026-09-23 16:00", exchange="LSEETF")
    check("30 min after the close -> kept", str(done.index[-1])[:10], "2026-09-23")
    us = sane_daily_bars(b, now="2026-09-23 16:00", exchange="")
    check("the same moment is mid-session in New York -> dropped for a US line", str(us.index[-1])[:10], "2026-09-22")
    check("None and empty pass through", (sane_daily_bars(None), len(sane_daily_bars(b.iloc[:0]))), (None, 0))
    check("everything still open -> empty frame, not an error", len(sane_daily_bars(b.iloc[-1:], now="2026-09-23 06:50", exchange="LSEETF")), 0)
    check("the input frame is not modified", len(b), 30)


def test_implausible_wicks_are_pulled_back_honest_ones_kept():
    from dashboard.data.providers import sane_daily_bars
    b = _daily(90)
    now = "2027-01-01"
    clean = sane_daily_bars(b, now=now)
    check("honest bars come back unchanged", bool((clean == b).all().all()), True)

    bad = b.copy()
    i = bad.index[70]; body_top = max(bad.loc[i, "open"], bad.loc[i, "close"])
    bad.loc[i, "high"] = body_top * 1.09                      # CSPX.L style: high 9% above the body
    j = bad.index[75]; body_bot = min(bad.loc[j, "open"], bad.loc[j, "close"])
    bad.loc[j, "low"] = 0.0                                   # a zero low
    k = bad.index[80]
    bad.loc[k, "high"] = max(bad.loc[k, "open"], bad.loc[k, "close"]) * 0.99   # impossible: high inside the body
    m = bad.index[60]; m_top = max(bad.loc[m, "open"], bad.loc[m, "close"])
    bad.loc[m, "high"] = m_top * 1.025                        # a 2.5% wick: under the 3% floor, plausible
    out = sane_daily_bars(bad, now=now)
    check("9% high pulled back to the body", round(out.loc[i, "high"], 6), round(body_top, 6))
    check("zero low pulled back to the body", round(out.loc[j, "low"], 6), round(body_bot, 6))
    check("impossible high repaired", round(out.loc[k, "high"], 6), round(max(bad.loc[k, "open"], bad.loc[k, "close"]), 6))
    check("2.5% wick kept", round(out.loc[m, "high"], 6), round(m_top * 1.025, 6))
    check("opens and closes never change", bool((out[["open", "close"]] == bad[["open", "close"]]).all().all()), True)
    check("only the 3 bad values changed", int((out != bad).sum().sum()), 3)

    # a volatile line (silver-like, ~2% median daily move): a real 8% intraday low is kept
    v = _daily(90, px=40.0, step=0.03, seed=5)
    d = v.index[80]; v_bot = min(v.loc[d, "open"], v.loc[d, "close"])
    v.loc[d, "low"] = v_bot * 0.92
    check("8% low on a volatile line kept (within 6x its median move)",
          round(sane_daily_bars(v, now=now).loc[d, "low"], 6), round(v_bot * 0.92, 6))


def test_replay_paper_159_phantom_pre_open_stop():
    """PAPER #159 CSPX long, entry 837.05, stop 822.98, target 879.26, opened 2026-09-22 17:37 UTC.
    At 06:50 UTC on Sep 23 the day's bar already existed with a low under the stop."""
    from dashboard.core import paper
    from dashboard.data.providers import sane_daily_bars
    b = _daily(30, start="2026-08-13", px=838.0, step=0.002)
    b.iloc[-2] = [838.11, 839.71, 835.31, 837.05]             # Sep 22, as Yahoo has it
    b.iloc[-1] = [838.42, 839.02, 0.0, 838.42]                # Sep 23 pre-open bar with a bogus low
    b.index = b.index.tz_localize("UTC")
    entry_ts = pd.Timestamp("2026-09-22 17:37", tz="UTC")
    win = lambda f: f[f.index > entry_ts]
    raw = paper.resolve("long", 837.05, 822.98, 879.26, win(b))
    check("raw bars: stopped out on the phantom bar", (raw[0], str(raw[2])[:10]), ("LOSS", "2026-09-23"))
    pre = paper.resolve("long", 837.05, 822.98, 879.26, win(sane_daily_bars(b, now="2026-09-23 06:50", exchange="LSEETF")))
    check("filtered, 06:50 UTC: no completed bar after entry -> still open", pre, None)
    b.iloc[-1] = [838.42, 839.02, 829.90, 832.67]             # the bar as it really closed
    post = paper.resolve("long", 837.05, 822.98, 879.26, win(sane_daily_bars(b, now="2026-09-23 16:30", exchange="LSEETF")))
    check("filtered, after the close: low 829.90 is above the stop -> no stop-out",
          post[0] if post else None, "EXPIRED")               # resolve() reports the last close; _outcome_for keeps it OPEN until the horizon


def test_bad_high_cannot_book_a_win():
    from dashboard.core import paper
    from dashboard.data.providers import sane_daily_bars
    b = _daily(80, start="2025-09-01", px=735.0, step=0.004)
    for x in b.index[-5:]:
        b.loc[x, ["open", "high", "low", "close"]] = [733.0, 734.5, 731.5, 733.0]   # quiet days around it
    d = b.index[-3]
    b.loc[d, ["open", "high", "low", "close"]] = [732.86, 800.00, 721.67, 731.81]   # CSPX.L week of 2025-12-15, verbatim
    after = b[b.index >= b.index[-5]]
    raw = paper.resolve("long", 735.0, 715.0, 795.0, after)
    check("raw bars: the 800.00 high books a win at the 795 target", raw[0], "WIN")
    fixed = sane_daily_bars(b, now="2027-01-01", exchange="LSEETF")
    out = paper.resolve("long", 735.0, 715.0, 795.0, fixed[fixed.index >= b.index[-5]])
    check("filtered: the high is pulled back to 732.86 -> no win", (out[0], round(fixed.loc[d, "high"], 2)), ("EXPIRED", 732.86))
    check("the real low is untouched", round(fixed.loc[d, "low"], 2), 721.67)
    out2 = paper.resolve("long", 735.0, 722.0, 795.0, fixed[fixed.index >= b.index[-5]])
    check("a stop at 722 is still hit by that real low", out2[0], "LOSS")


def test_flag_and_broker_gate():
    from dashboard.data import providers
    from dashboard.instruments import active_by_key
    b = _daily(30, start="2026-08-13")
    b.iloc[-1, b.columns.get_loc("low")] = 0.0
    inst = active_by_key("CSPX")
    with mock.patch.object(providers, "get_ohlc", return_value=b) as g:
        with mock.patch.dict(os.environ, {"BROKER": "ib", "RESOLVE_SANE_BARS": "0"}):
            check("flag off -> the raw frame, untouched (LIVE until approved)", providers.get_resolution_ohlc(inst) is b, True)
        with mock.patch.dict(os.environ, {"BROKER": "ib"}):
            os.environ.pop("RESOLVE_SANE_BARS", None)
            check("flag unset -> off", providers.get_resolution_ohlc(inst) is b, True)
        with mock.patch.dict(os.environ, {"BROKER": "mt5", "RESOLVE_SANE_BARS": "1"}):
            check("MT5 broker bars are not filtered", providers.get_resolution_ohlc(inst) is b, True)
        with mock.patch.dict(os.environ, {"BROKER": "ib", "RESOLVE_SANE_BARS": "1"}):
            out = providers.get_resolution_ohlc(inst)
            check("flag on -> filtered: no zero low left", bool((out["low"] > 0).all()), True)
            check("CSPX is filtered on the London clock", getattr(inst, "ib_exchange", ""), "LSEETF")
        check("it asks for 1 year of daily bars", g.call_args.kwargs, {"period": "1y", "interval": "1d"})
    with mock.patch.object(providers, "get_ohlc", return_value=None):
        with mock.patch.dict(os.environ, {"BROKER": "ib", "RESOLVE_SANE_BARS": "1"}):
            check("no data -> None", providers.get_resolution_ohlc(inst), None)


def test_service_resolves_through_the_filter():
    import inspect
    from dashboard.web import service
    src = inspect.getsource(service)
    check("paper.resolve_open and shadow.resolve_open both use get_resolution_ohlc", src.count("resolve_open(get_resolution_ohlc"), 2)
    check("no resolver call is left on raw get_ohlc", "resolve_open(lambda inst: get_ohlc" in src, False)


if __name__ == "__main__":
    for _name, _fn in list(globals().items()):
        if _name.startswith("test_") and callable(_fn):
            try:
                _fn()
            except AssertionError:
                pass
    print()
    if _fails:
        print(f"{len(_fails)} FAILED: {_fails}")
        raise SystemExit(1)
    print("all tests passed.")
