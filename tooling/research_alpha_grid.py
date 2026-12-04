#!/usr/bin/env python3
"""
Tests 5 distinct 1h/4h swing & trend-following architectures strictly out-of-sample
on 365 days of Binance BTC/ETH/SOL data (Revolut X Spot vs Hyperliquid Perps).
"""
import json
import math
import time
import urllib.request
from dataclasses import dataclass
from typing import Callable, Dict, List, Tuple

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
                req = urllib.request.Request(url, headers={"User-Agent": "quant-core-alpha/1.0"})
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


def calc_atr_rsi(ohlcv: np.ndarray):
    ts, o, h, l, c, v = [ohlcv[:, i] for i in range(6)]
    n = len(c)
    tr = np.zeros(n)
    tr[0] = h[0] - l[0]
    for i in range(1, n):
        tr[i] = max(h[i] - l[i], abs(h[i] - c[i - 1]), abs(l[i] - c[i - 1]))
    atr = ema(tr, 14)
    diff = np.diff(c, prepend=c[0])
    ag = ema(np.where(diff > 0, diff, 0.0), 14)
    al = ema(np.where(diff < 0, -diff, 0.0), 14)
    rsi = 100.0 - 100.0 / (1.0 + ag / np.maximum(al, 1e-12))
    return ts, o, h, l, c, v, atr, rsi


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
        # Revolut X: 0% maker entry (+2bps round/slip), 0% maker TP or 0.09% taker + 5bps slip on trail/SL
        entry_c = 0.0002
        exit_c = 0.0000 if t.exit_kind == "TP" else 0.0014
    else:
        # Hyperliquid Perps: 0.015% maker entry (+1bp), 0.045% taker + 3bps slip on trail/SL
        entry_c = 0.00025
        exit_c = 0.00015 if t.exit_kind == "TP" else 0.00075
    return t.raw_ret - entry_c - exit_c


def run_trail_exit(o, h, l, c, atr, start_i, direction, sl_mult, trail_mult, max_bars, fixed_tp_mult=0.0):
    n = len(c)
    entry_p = o[start_i]
    stop = entry_p - sl_mult * atr[start_i - 1] if direction == 1 else entry_p + sl_mult * atr[start_i - 1]
    tp = (entry_p + fixed_tp_mult * atr[start_i - 1] if direction == 1 else entry_p - fixed_tp_mult * atr[start_i - 1]) if fixed_tp_mult > 0 else None
    best_p = entry_p
    end_i = min(start_i + max_bars, n - 1)

    for j in range(start_i, end_i + 1):
        cur_atr = atr[j - 1] if not np.isnan(atr[j - 1]) else atr[start_i - 1]
        if direction == 1:
            if l[j] <= stop:
                return j, stop, "SL"
            if tp is not None and h[j] >= tp:
                return j, tp, "TP"
            if h[j] > best_p:
                best_p = h[j]
                if trail_mult > 0:
                    stop = max(stop, best_p - trail_mult * cur_atr)
        else:
            if h[j] >= stop:
                return j, stop, "SL"
            if tp is not None and l[j] <= tp:
                return j, tp, "TP"
            if l[j] < best_p:
                best_p = l[j]
                if trail_mult > 0:
                    stop = min(stop, best_p + trail_mult * cur_atr)
    return end_i, c[end_i], "TIME"


def strat_4h_donchian_trail(sym: str, data4h: np.ndarray, lookback=20, sl_m=2.0, trail_m=2.5) -> List[Trade]:
    ts, o, h, l, c, v, atr, rsi = calc_atr_rsi(data4h)
    e50 = ema(c, 50)
    trades = []
    busy = 0
    for i in range(60, len(c) - 2):
        if i < busy or np.isnan(e50[i]) or np.isnan(atr[i]):
            continue
        hi = np.max(h[i - lookback : i])
        lo = np.min(l[i - lookback : i])
        direction = 0
        if c[i] > hi and c[i] > e50[i]:
            direction = 1
        elif c[i] < lo and c[i] < e50[i]:
            direction = -1
        if direction == 0:
            continue
        ej, ep, kind = run_trail_exit(o, h, l, c, atr, i + 1, direction, sl_m, trail_m, max_bars=90)
        trades.append(Trade(sym, ts[i + 1], ts[ej], direction, direction * (ep - o[i + 1]) / o[i + 1], kind))
        busy = ej + 1
    return trades


def strat_4h_ema_cross_trail(sym: str, data4h: np.ndarray, fast=12, slow=26, sl_m=2.0, trail_m=2.8) -> List[Trade]:
    ts, o, h, l, c, v, atr, rsi = calc_atr_rsi(data4h)
    ef, es = ema(c, fast), ema(c, slow)
    e100 = ema(c, 100)
    trades = []
    busy = 0
    for i in range(105, len(c) - 2):
        if i < busy or np.isnan(e100[i]) or np.isnan(atr[i]):
            continue
        direction = 0
        if ef[i] > es[i] and ef[i - 1] <= es[i - 1] and c[i] > e100[i]:
            direction = 1
        elif ef[i] < es[i] and ef[i - 1] >= es[i - 1] and c[i] < e100[i]:
            direction = -1
        if direction == 0:
            continue
        ej, ep, kind = run_trail_exit(o, h, l, c, atr, i + 1, direction, sl_m, trail_m, max_bars=120)
        trades.append(Trade(sym, ts[i + 1], ts[ej], direction, direction * (ep - o[i + 1]) / o[i + 1], kind))
        busy = ej + 1
    return trades


def strat_4h_pullback_trail(sym: str, data4h: np.ndarray) -> List[Trade]:
    ts, o, h, l, c, v, atr, rsi = calc_atr_rsi(data4h)
    e20, e50 = ema(c, 20), ema(c, 50)
    trades = []
    busy = 0
    for i in range(60, len(c) - 2):
        if i < busy or np.isnan(e50[i]) or np.isnan(atr[i]):
            continue
        direction = 0
        # Strict trend-aligned pullback (ZERO falling-knife catches against trend)
        if e20[i] > e50[i] and c[i] > e50[i] and rsi[i - 1] < 45 and rsi[i] > rsi[i - 1] and c[i] > o[i]:
            direction = 1
        elif e20[i] < e50[i] and c[i] < e50[i] and rsi[i - 1] > 55 and rsi[i] < rsi[i - 1] and c[i] < o[i]:
            direction = -1
        if direction == 0:
            continue
        ej, ep, kind = run_trail_exit(o, h, l, c, atr, i + 1, direction, 1.8, 2.5, max_bars=60)
        trades.append(Trade(sym, ts[i + 1], ts[ej], direction, direction * (ep - o[i + 1]) / o[i + 1], kind))
        busy = ej + 1
    return trades


def strat_4h_squeeze_breakout(sym: str, data4h: np.ndarray) -> List[Trade]:
    ts, o, h, l, c, v, atr, rsi = calc_atr_rsi(data4h)
    e50 = ema(c, 50)
    trades = []
    busy = 0
    for i in range(60, len(c) - 2):
        if i < busy or np.isnan(e50[i]) or np.isnan(atr[i]):
            continue
        win = c[i - 20 : i]
        mu, sd = np.mean(win), np.std(win)
        width = (4.0 * sd) / max(mu, 1e-9)
        prev_widths = [(4.0 * np.std(c[k - 20 : k])) / max(np.mean(c[k - 20 : k]), 1e-9) for k in range(i - 20, i)]
        compressed = width <= np.percentile(prev_widths, 40)
        vol_ok = v[i] > 1.2 * np.mean(v[i - 20 : i])
        direction = 0
        if compressed and vol_ok and c[i] > mu + 1.8 * sd and c[i] > e50[i]:
            direction = 1
        elif compressed and vol_ok and c[i] < mu - 1.8 * sd and c[i] < e50[i]:
            direction = -1
        if direction == 0:
            continue
        ej, ep, kind = run_trail_exit(o, h, l, c, atr, i + 1, direction, 2.0, 2.6, max_bars=90)
        trades.append(Trade(sym, ts[i + 1], ts[ej], direction, direction * (ep - o[i + 1]) / o[i + 1], kind))
        busy = ej + 1
    return trades


def strat_1h_strict_trend_pullback(sym: str, data1h: np.ndarray) -> List[Trade]:
    ts, o, h, l, c, v, atr, rsi = calc_atr_rsi(data1h)
    e50, e200 = ema(c, 50), ema(c, 200)
    trades = []
    busy = 0
    for i in range(210, len(c) - 2):
        if i < busy or np.isnan(e200[i]) or np.isnan(atr[i]) or (atr[i] / c[i]) < 0.004:
            continue
        direction = 0
        if e50[i] > e200[i] and c[i] > e200[i] and rsi[i - 1] < 40 and rsi[i] > rsi[i - 1] and c[i] > c[i - 1]:
            direction = 1
        elif e50[i] < e200[i] and c[i] < e200[i] and rsi[i - 1] > 60 and rsi[i] < rsi[i - 1] and c[i] < c[i - 1]:
            direction = -1
        if direction == 0:
            continue
        ej, ep, kind = run_trail_exit(o, h, l, c, atr, i + 1, direction, 1.8, 2.4, max_bars=48)
        trades.append(Trade(sym, ts[i + 1], ts[ej], direction, direction * (ep - o[i + 1]) / o[i + 1], kind))
        busy = ej + 1
    return trades


def eval_portfolio(trades: List[Trade], mode: str, start_ts: float, end_ts: float, leverage: float = 1.0):
    selected = [t for t in trades if t.entry_ts >= start_ts and (mode == "PERP" or t.direction == 1)]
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
    wins = arr[arr > 0].sum()
    losses = abs(arr[arr < 0].sum())
    pf = float(wins / max(losses, 1e-9))
    sd = float(np.std(arr))
    sh = (float(np.mean(arr)) / sd) * math.sqrt(len(arr) * (365.0 / days)) if sd > 1e-12 else 0.0
    eq = np.cumprod(1.0 + 0.887 * leverage * arr)
    peak = np.maximum.accumulate(eq)
    dd = float(np.max((peak - eq) / peak) * 100.0)
    tot = float(eq[-1] - 1.0)
    ret_4w = (max(0.01, 1.0 + tot)) ** (28.0 / days) - 1.0
    return dict(n=len(arr), wr=wr, bps=bps, pf=pf, sh=sh, dd=dd, p50=50.72 * ret_4w, p1k=1000.0 * ret_4w)


def main():
    d1h, d4h = {}, {}
    for sym in SYMBOLS:
        print(f"[FETCH] {sym} 1h & 4h (365d)...", flush=True)
        d1h[sym] = fetch_klines(sym, "1h", DAYS_BACK)
        d4h[sym] = fetch_klines(sym, "4h", DAYS_BACK)

    end_ts = min(d4h[s][-1, 0] for s in SYMBOLS)
    start_365 = max(d4h[s][0, 0] for s in SYMBOLS)
    start_oos = end_ts - 105.0 * 86400_000.0  # Last ~3.5 months (Aug-Nov 2026 bear stress window)

    strats = [
        ("S1: 4h Donchian-20 + 2.5ATR Trail", lambda s: strat_4h_donchian_trail(s, d4h[s], 20, 2.0, 2.5)),
        ("S2: 4h Donchian-12 + 2.2ATR Trail", lambda s: strat_4h_donchian_trail(s, d4h[s], 12, 1.8, 2.2)),
        ("S3: 4h EMA 12/26 Cross + Trail",    lambda s: strat_4h_ema_cross_trail(s, d4h[s])),
        ("S4: 4h Strict Pullback + Trail",    lambda s: strat_4h_pullback_trail(s, d4h[s])),
        ("S5: 4h Squeeze Breakout + Trail",   lambda s: strat_4h_squeeze_breakout(s, d4h[s])),
        ("S6: 1h Strict EMA50/200 + Trail",   lambda s: strat_1h_strict_trend_pullback(s, d1h[s])),
    ]

    for mode, label in [("SPOT", "REVOLUT X SPOT (Long-Only, 1x, $45 Single Slot)"),
                        ("PERP", "HYPERLIQUID PERPS (Long+Short, 1x, $45 Single Slot)")]:
        print(f"\n==================== {label} ====================")
        print(f"{'Strategy':<34} | {'Win':<4} | {'N':>3} | {'WR%':>5} | {'Edge':>7} | {'PF':>4} | {'Sh':>5} | {'DD%':>5} | {'4w@$50':>7} | {'4w@$1k':>8}")
        print("-" * 108)
        for name, fn in strats:
            all_t = []
            for s in SYMBOLS:
                all_t.extend(fn(s))
            for win_lbl, st in [("365d", start_365), ("OOS ", start_oos)]:
                m = eval_portfolio(all_t, mode, st, end_ts, leverage=1.0)
                print(
                    f"{name if win_lbl=='365d' else '':<34} | {win_lbl} | {m['n']:>3} | {m['wr']:>5.1f} | "
                    f"{m['bps']:>+6.0f}b | {m['pf']:>4.2f} | {m['sh']:>+5.2f} | {m['dd']:>5.1f} | "
                    f"{m['p50']:>+7.2f} | {m['p1k']:>+8.2f}"
                )
        if mode == "PERP":
            print("\n  [Note: At conservative 2x isolated perp sizing on the best strategy, multiply 4w USD and DD% by ~2x]")


if __name__ == "__main__":
    main()
