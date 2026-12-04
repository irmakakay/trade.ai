#!/usr/bin/env python3
"""
Alpha Grid v2: Mean-Reversion (Maker TP), Failed-Breakout Sweep Fades,
Chop-Filtered S6, and Cross-Sectional Relative Strength (365d + 105d OOS).
"""
import json
import math
import time
import urllib.request
from dataclasses import dataclass
from typing import Dict, List

import numpy as np

SYMBOLS = ["BTCUSDT", "ETHUSDT", "SOLUSDT"]
DAYS_BACK = 365


def fetch_klines(symbol: str, interval: str, days: int = DAYS_BACK) -> np.ndarray:
    step_ms = 3600_000 if interval == "1h" else 4 * 3600_000
    now_ms = int(time.time() * 1000)
    cursor = now_ms - days * 24 * 3600 * 1000
    rows = []
    hosts = ["https://data-api.binance.vision", "https://api.binance.com"]
    while cursor < now_ms - step_ms:
        batch = None
        for host in hosts:
            url = f"{host}/api/v3/klines?symbol={symbol}&interval={interval}&startTime={cursor}&limit=1000"
            try:
                req = urllib.request.Request(url, headers={"User-Agent": "quant-core-alpha-v2/1.0"})
                with urllib.request.urlopen(req, timeout=15) as resp:
                    batch = json.loads(resp.read().decode("utf-8"))
                break
            except Exception:
                continue
        if not batch:
            break
        for k in batch:
            rows.append([float(k[0]), float(k[1]), float(k[2]), float(k[3]), float(k[4]), float(k[5])])
        last_ts = int(batch[-1][0])
        if len(batch) < 1000 or last_ts <= cursor:
            break
        cursor = last_ts + step_ms
    arr = np.array(rows, dtype=np.float64)
    _, idx = np.unique(arr[:, 0], return_index=True)
    return arr[idx]


def ema(x: np.ndarray, p: int) -> np.ndarray:
    out = np.full_like(x, np.nan)
    if len(x) < p:
        return out
    a = 2.0 / (p + 1.0)
    out[p - 1] = np.mean(x[:p])
    for i in range(p, len(x)):
        out[i] = a * x[i] + (1.0 - a) * out[i - 1]
    return out


def indicators(ohlcv: np.ndarray):
    ts, o, h, l, c, v = [ohlcv[:, i] for i in range(6)]
    n = len(c)
    tr = np.zeros(n)
    plus_dm = np.zeros(n)
    minus_dm = np.zeros(n)
    tr[0] = h[0] - l[0]
    for i in range(1, n):
        tr[i] = max(h[i] - l[i], abs(h[i] - c[i - 1]), abs(l[i] - c[i - 1]))
        up = h[i] - h[i - 1]
        dn = l[i - 1] - l[i]
        plus_dm[i] = up if (up > dn and up > 0) else 0.0
        minus_dm[i] = dn if (dn > up and dn > 0) else 0.0

    atr = ema(tr, 14)
    pdi = 100.0 * ema(plus_dm, 14) / np.maximum(atr, 1e-12)
    mdi = 100.0 * ema(minus_dm, 14) / np.maximum(atr, 1e-12)
    dx = 100.0 * np.abs(pdi - mdi) / np.maximum(pdi + mdi, 1e-12)
    adx = ema(np.nan_to_num(dx, nan=0.0), 14)

    diff = np.diff(c, prepend=c[0])
    ag = ema(np.where(diff > 0, diff, 0.0), 14)
    al = ema(np.where(diff < 0, -diff, 0.0), 14)
    rsi = 100.0 - 100.0 / (1.0 + ag / np.maximum(al, 1e-12))

    z20 = np.zeros(n)
    sma20 = np.full(n, np.nan)
    for i in range(20, n):
        w = c[i - 20 : i]
        m = np.mean(w)
        s = np.std(w)
        sma20[i] = m
        z20[i] = (c[i] - m) / s if s > 1e-12 else 0.0

    return ts, o, h, l, c, v, atr, rsi, adx, sma20, z20


@dataclass
class Trade:
    symbol: str
    entry_ts: float
    exit_ts: float
    direction: int
    raw_ret: float
    exit_kind: str


def net_ret(t: Trade, mode: str) -> float:
    if mode == "SPOT":
        entry_c = 0.0002
        exit_c = 0.0000 if t.exit_kind == "TP" else 0.0014
    else:
        entry_c = 0.00025
        exit_c = 0.00015 if t.exit_kind == "TP" else 0.00075
    return t.raw_ret - entry_c - exit_c


def sim_fixed_exit(o, h, l, c, start_i, direction, sl_p, tp_p, max_bars):
    end_i = min(start_i + max_bars, len(c) - 1)
    for j in range(start_i, end_i + 1):
        # Conservative tie-break: check SL before TP on the same bar
        if direction == 1:
            if l[j] <= sl_p:
                return j, sl_p, "SL"
            if h[j] >= tp_p:
                return j, tp_p, "TP"
        else:
            if h[j] >= sl_p:
                return j, sl_p, "SL"
            if l[j] <= tp_p:
                return j, tp_p, "TP"
    return end_i, c[end_i], "TIME"


def strat_m1_zscore_reversion(sym: str, data: np.ndarray, max_bars: int = 24, z_th: float = 2.0) -> List[Trade]:
    ts, o, h, l, c, v, atr, rsi, adx, sma20, z20 = indicators(data)
    trades = []
    busy = 0
    for i in range(30, len(c) - 2):
        if i < busy or np.isnan(atr[i]) or np.isnan(sma20[i]) or (atr[i] / c[i]) < 0.004:
            continue
        direction = 0
        # Mean reversion when price stretched >2 sigma and turns back, not in extreme parabolic trend
        if z20[i - 1] < -z_th and c[i] > o[i] and rsi[i] < 40 and adx[i] < 38:
            direction = 1
        elif z20[i - 1] > z_th and c[i] < o[i] and rsi[i] > 60 and adx[i] < 38:
            direction = -1
        if direction == 0:
            continue

        ep = o[i + 1]
        sl_p = ep - 2.0 * atr[i] if direction == 1 else ep + 2.0 * atr[i]
        # Target mean (sma20) capped at minimum 1.4 ATR so reward clears friction
        tp_dist = max(abs(sma20[i] - ep), 1.4 * atr[i])
        tp_p = ep + tp_dist if direction == 1 else ep - tp_dist
        ej, xp, kind = sim_fixed_exit(o, h, l, c, i + 1, direction, sl_p, tp_p, max_bars)
        trades.append(Trade(sym, ts[i + 1], ts[ej], direction, direction * (xp - ep) / ep, kind))
        busy = ej + 1
    return trades


def strat_m2_sweep_fade(sym: str, data: np.ndarray, lookback: int = 20, max_bars: int = 24) -> List[Trade]:
    ts, o, h, l, c, v, atr, rsi, adx, sma20, z20 = indicators(data)
    trades = []
    busy = 0
    for i in range(lookback + 10, len(c) - 2):
        if i < busy or np.isnan(atr[i]) or (atr[i] / c[i]) < 0.004:
            continue
        prev_hi = np.max(h[i - lookback : i])
        prev_lo = np.min(l[i - lookback : i])
        mid = 0.5 * (prev_hi + prev_lo)
        direction = 0
        # Liquidity sweep: wick breaks 20-bar low/high but closes back inside range
        if l[i] < prev_lo and c[i] > prev_lo and c[i] > o[i]:
            direction = 1
        elif h[i] > prev_hi and c[i] < prev_hi and c[i] < o[i]:
            direction = -1
        if direction == 0:
            continue

        ep = o[i + 1]
        sl_p = (l[i] - 0.5 * atr[i]) if direction == 1 else (h[i] + 0.5 * atr[i])
        risk = max(abs(ep - sl_p), 1.0 * atr[i])
        sl_p = ep - risk if direction == 1 else ep + risk
        tp_dist = max(abs(mid - ep), 1.6 * risk)
        tp_p = ep + tp_dist if direction == 1 else ep - tp_dist
        ej, xp, kind = sim_fixed_exit(o, h, l, c, i + 1, direction, sl_p, tp_p, max_bars)
        trades.append(Trade(sym, ts[i + 1], ts[ej], direction, direction * (xp - ep) / ep, kind))
        busy = ej + 1
    return trades


def strat_m3_s6_upgraded(sym: str, data1h: np.ndarray, adx_min: float = 20.0, rr: float = 2.2) -> List[Trade]:
    ts, o, h, l, c, v, atr, rsi, adx, sma20, z20 = indicators(data1h)
    e50, e200 = ema(c, 50), ema(c, 200)
    trades = []
    busy = 0
    for i in range(210, len(c) - 2):
        if i < busy or np.isnan(e200[i]) or np.isnan(atr[i]) or (atr[i] / c[i]) < 0.004:
            continue
        # Trend separation & ADX chop filter (skip flat EMA50/200 tangles)
        sep_atr = abs(e50[i] - e200[i]) / max(atr[i], 1e-9)
        if adx[i] < adx_min or sep_atr < 1.2:
            continue
        direction = 0
        if e50[i] > e200[i] and c[i] > e200[i] and rsi[i - 1] < 40 and rsi[i] > rsi[i - 1] and c[i] > c[i - 1]:
            direction = 1
        elif e50[i] < e200[i] and c[i] < e200[i] and rsi[i - 1] > 60 and rsi[i] < rsi[i - 1] and c[i] < c[i - 1]:
            direction = -1
        if direction == 0:
            continue

        ep = o[i + 1]
        risk = 1.6 * atr[i]
        sl_p = ep - risk if direction == 1 else ep + risk
        tp_p = ep + rr * risk if direction == 1 else ep - rr * risk
        ej, xp, kind = sim_fixed_exit(o, h, l, c, i + 1, direction, sl_p, tp_p, max_bars=48)
        trades.append(Trade(sym, ts[i + 1], ts[ej], direction, direction * (xp - ep) / ep, kind))
        busy = ej + 1
    return trades


def eval_cross_sectional(d4h: Dict[str, np.ndarray], start_ts: float, end_ts: float, lookback: int = 18, hold: int = 6):
    """Market-neutral 4h pairs: Long strongest 3-day momentum, Short weakest, rebalance every 24h (6 bars)."""
    common_ts = sorted(set(d4h["BTCUSDT"][:, 0]) & set(d4h["ETHUSDT"][:, 0]) & set(d4h["SOLUSDT"][:, 0]))
    idx_map = {s: {row[0]: k for k, row in enumerate(d4h[s])} for s in SYMBOLS}
    rets = []
    i = lookback
    while i < len(common_ts) - hold - 1:
        t0 = common_ts[i]
        if t0 < start_ts:
            i += 1
            continue
        if t0 > end_ts:
            break
        moms = {}
        for s in SYMBOLS:
            k = idx_map[s][t0]
            k_prev = idx_map[s][common_ts[i - lookback]]
            moms[s] = (d4h[s][k, 4] - d4h[s][k_prev, 4]) / d4h[s][k_prev, 4]
        ranked = sorted(moms.items(), key=lambda kv: kv[1])
        weak_s, strong_s = ranked[0][0], ranked[-1][0]
        # Enter next bar open, exit after `hold` 4h bars
        t_ent = common_ts[i + 1]
        t_ext = common_ts[i + 1 + hold]
        r_long = (d4h[strong_s][idx_map[strong_s][t_ext], 1] - d4h[strong_s][idx_map[strong_s][t_ent], 1]) / d4h[strong_s][idx_map[strong_s][t_ent], 1]
        r_short = (d4h[weak_s][idx_map[weak_s][t_ent], 1] - d4h[weak_s][idx_map[weak_s][t_ext], 1]) / d4h[weak_s][idx_map[weak_s][t_ent], 1]
        # 50% capital each leg; Hyperliquid maker/taker blended cost ~6bps round-trip per leg
        net_spread = 0.5 * (r_long + r_short) - 0.0006
        rets.append(net_spread)
        i += hold

    days = max((end_ts - start_ts) / 86400_000.0, 1.0)
    if not rets:
        return dict(n=0, wr=0, bps=0, pf=0, sh=0, dd=0, p50=0, p1k=0)
    arr = np.array(rets)
    wr = float(np.mean(arr > 0) * 100.0)
    bps = float(np.mean(arr) * 10_000.0)
    pf = float(arr[arr > 0].sum() / max(abs(arr[arr < 0].sum()), 1e-9))
    sd = float(np.std(arr))
    sh = (float(np.mean(arr)) / sd) * math.sqrt(len(arr) * (365.0 / days)) if sd > 1e-12 else 0.0
    eq = np.cumprod(1.0 + 0.887 * arr)
    dd = float(np.max((np.maximum.accumulate(eq) - eq) / np.maximum.accumulate(eq)) * 100.0)
    ret_4w = (max(0.01, float(eq[-1]))) ** (28.0 / days) - 1.0
    return dict(n=len(arr), wr=wr, bps=bps, pf=pf, sh=sh, dd=dd, p50=50.72 * ret_4w, p1k=1000.0 * ret_4w)


def eval_portfolio(trades: List[Trade], mode: str, start_ts: float, end_ts: float, side_filter: int = 0):
    selected = [
        t for t in trades
        if t.entry_ts >= start_ts
        and (mode == "PERP" or t.direction == 1)
        and (side_filter == 0 or t.direction == side_filter)
    ]
    selected.sort(key=lambda t: t.entry_ts)
    busy_until = 0.0
    rets = []
    for t in selected:
        if t.entry_ts < busy_until:
            continue
        rets.append(net_ret(t, mode))
        busy_until = t.exit_ts

    days = max((end_ts - start_ts) / 86400_000.0, 1.0)
    if not rets:
        return dict(n=0, wr=0.0, bps=0.0, pf=0.0, sh=0.0, dd=0.0, p50=0.0, p1k=0.0)
    arr = np.array(rets)
    wr = float(np.mean(arr > 0) * 100.0)
    bps = float(np.mean(arr) * 10_000.0)
    pf = float(arr[arr > 0].sum() / max(abs(arr[arr < 0].sum()), 1e-9))
    sd = float(np.std(arr))
    sh = (float(np.mean(arr)) / sd) * math.sqrt(len(arr) * (365.0 / days)) if sd > 1e-12 else 0.0
    eq = np.cumprod(1.0 + 0.887 * arr)
    dd = float(np.max((np.maximum.accumulate(eq) - eq) / np.maximum.accumulate(eq)) * 100.0)
    ret_4w = (max(0.01, float(eq[-1]))) ** (28.0 / days) - 1.0
    return dict(n=len(arr), wr=wr, bps=bps, pf=pf, sh=sh, dd=dd, p50=50.72 * ret_4w, p1k=1000.0 * ret_4w)


def main():
    d1h, d4h = {}, {}
    for sym in SYMBOLS:
        print(f"[FETCH] {sym} 1h & 4h (365d)...", flush=True)
        d1h[sym] = fetch_klines(sym, "1h", DAYS_BACK)
        d4h[sym] = fetch_klines(sym, "4h", DAYS_BACK)

    end_ts = min(d4h[s][-1, 0] for s in SYMBOLS)
    start_365 = max(d4h[s][0, 0] for s in SYMBOLS)
    start_oos = end_ts - 105.0 * 86400_000.0

    strats = [
        ("M1a: 1h Z-Score Reversion (Maker TP)", lambda s: strat_m1_zscore_reversion(s, d1h[s], 24, 2.0)),
        ("M1b: 4h Z-Score Reversion (Maker TP)", lambda s: strat_m1_zscore_reversion(s, d4h[s], 18, 1.8)),
        ("M2a: 1h Liquidity Sweep Fade",         lambda s: strat_m2_sweep_fade(s, d1h[s], 20, 24)),
        ("M2b: 4h Liquidity Sweep Fade",         lambda s: strat_m2_sweep_fade(s, d4h[s], 20, 18)),
        ("M3a: S6+ ADX>=20 + 2.2R Maker TP",     lambda s: strat_m3_s6_upgraded(s, d1h[s], 20.0, 2.2)),
        ("M3b: S6+ ADX>=25 + 2.5R Maker TP",     lambda s: strat_m3_s6_upgraded(s, d1h[s], 25.0, 2.5)),
    ]

    for mode, label in [("SPOT", "REVOLUT X SPOT (Long-Only, 0% Maker TP, $45 Single Slot)"),
                        ("PERP", "HYPERLIQUID PERPS (Long+Short, 1x, $45 Single Slot)")]:
        print(f"\n==================== {label} ====================")
        print(f"{'Strategy':<37} | {'Win':<4} | {'N':>3} | {'WR%':>5} | {'Edge':>7} | {'PF':>4} | {'Sh':>5} | {'DD%':>5} | {'4w@$50':>7} | {'4w@$1k':>8}")
        print("-" * 111)
        for name, fn in strats:
            all_t = []
            for s in SYMBOLS:
                all_t.extend(fn(s))
            for win_lbl, st in [("365d", start_365), ("OOS ", start_oos)]:
                m = eval_portfolio(all_t, mode, st, end_ts)
                print(
                    f"{name if win_lbl=='365d' else '':<37} | {win_lbl} | {m['n']:>3} | {m['wr']:>5.1f} | "
                    f"{m['bps']:>+6.0f}b | {m['pf']:>4.2f} | {m['sh']:>+5.2f} | {m['dd']:>5.1f} | "
                    f"{m['p50']:>+7.2f} | {m['p1k']:>+8.2f}"
                )

    print("\n==================== M4: MARKET-NEUTRAL PAIRS (LONG STRONG / SHORT WEAK, 4h PERPS) ====================")
    print(f"{'Config':<37} | {'Win':<4} | {'N':>3} | {'WR%':>5} | {'Edge':>7} | {'PF':>4} | {'Sh':>5} | {'DD%':>5} | {'4w@$50':>7} | {'4w@$1k':>8}")
    print("-" * 111)
    for lbl, lb, hd in [("M4a: 3d Mom / 24h Hold (Momentum)", 18, 6), ("M4b: 7d Mom / 48h Hold (Momentum)", 42, 12)]:
        for win_lbl, st in [("365d", start_365), ("OOS ", start_oos)]:
            m = eval_cross_sectional(d4h, st, end_ts, lb, hd)
            print(
                f"{lbl if win_lbl=='365d' else '':<37} | {win_lbl} | {m['n']:>3} | {m['wr']:>5.1f} | "
                f"{m['bps']:>+6.0f}b | {m['pf']:>4.2f} | {m['sh']:>+5.2f} | {m['dd']:>5.1f} | "
                f"{m['p50']:>+7.2f} | {m['p1k']:>+8.2f}"
            )


if __name__ == "__main__":
    main()
