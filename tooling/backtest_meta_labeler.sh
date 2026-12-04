#!/usr/bin/env python3
"""
Phase 1 Offline Walk-Forward Backtester & PyTorch Meta-Labeler for quant-core.
Runs inside quant-core-nn-worker (PyTorch + NumPy + stdlib). Zero lookahead.
"""
import json
import math
import time
import urllib.request
from dataclasses import dataclass
from typing import Dict, List, Tuple

import numpy as np
import torch
import torch.nn as nn

SYMBOLS = ["BTCUSDT", "ETHUSDT", "SOLUSDT"]
DAYS_BACK = 365
SL_ATR_MULT = 1.5
TP_ATR_MULT = 2.5
MAX_HOLD_BARS = 24  # 24 hours on 1h bars

torch.manual_seed(42)
np.random.seed(42)


def fetch_klines_1h(symbol: str, days: int = DAYS_BACK) -> np.ndarray:
    """Fetch 1h OHLCV from Binance public API (fallback to data-api.binance.vision)."""
    now_ms = int(time.time() * 1000)
    cursor = now_ms - days * 24 * 3600 * 1000
    rows = []
    hosts = ["https://data-api.binance.vision", "https://api.binance.com"]

    while cursor < now_ms - 3600_000:
        batch = None
        for host in hosts:
            url = f"{host}/api/v3/klines?symbol={symbol}&interval=1h&startTime={cursor}&limit=1000"
            try:
                req = urllib.request.Request(url, headers={"User-Agent": "quant-core-backtest/1.0"})
                with urllib.request.urlopen(req, timeout=15) as resp:
                    batch = json.loads(resp.read().decode("utf-8"))
                break
            except Exception:
                continue
        if not batch:
            break
        for k in batch:
            rows.append([
                float(k[0]), float(k[1]), float(k[2]),
                float(k[3]), float(k[4]), float(k[5])
            ])
        last_ts = int(batch[-1][0])
        if len(batch) < 1000 or last_ts <= cursor:
            break
        cursor = last_ts + 3600_000

    arr = np.array(rows, dtype=np.float64)
    # Deduplicate by timestamp
    _, idx = np.unique(arr[:, 0], return_index=True)
    return arr[idx]


def ema(values: np.ndarray, period: int) -> np.ndarray:
    out = np.full_like(values, np.nan, dtype=np.float64)
    if len(values) < period:
        return out
    alpha = 2.0 / (period + 1.0)
    out[period - 1] = np.mean(values[:period])
    for i in range(period, len(values)):
        out[i] = alpha * values[i] + (1.0 - alpha) * out[i - 1]
    return out


def compute_indicators(ohlcv: np.ndarray) -> Dict[str, np.ndarray]:
    ts, o, h, l, c, v = [ohlcv[:, i] for i in range(6)]
    n = len(c)

    # 1h ATR-14
    tr = np.zeros(n)
    tr[0] = h[0] - l[0]
    for i in range(1, n):
        tr[i] = max(h[i] - l[i], abs(h[i] - c[i - 1]), abs(l[i] - c[i - 1]))
    atr14 = ema(tr, 14)
    atr_pct = atr14 / np.maximum(c, 1e-9)

    # 1h RSI-14
    diff = np.diff(c, prepend=c[0])
    gain = np.where(diff > 0, diff, 0.0)
    loss = np.where(diff < 0, -diff, 0.0)
    avg_gain = ema(gain, 14)
    avg_loss = ema(loss, 14)
    rs = avg_gain / np.maximum(avg_loss, 1e-12)
    rsi14 = 100.0 - (100.0 / (1.0 + rs))

    # 1h EMA-20, EMA-50, Bollinger %B (20), Volume z-score (24)
    ema20 = ema(c, 20)
    ema50 = ema(c, 50)
    bb_pos = np.full(n, 0.5)
    vol_z = np.zeros(n)
    high20 = np.full(n, np.nan)
    low20 = np.full(n, np.nan)

    for i in range(24, n):
        win_c = c[i - 20 : i]
        std_c = np.std(win_c)
        if std_c > 1e-12:
            bb_pos[i] = (c[i] - (np.mean(win_c) - 2.0 * std_c)) / (4.0 * std_c)
        high20[i] = np.max(h[i - 20 : i])
        low20[i] = np.min(l[i - 20 : i])
        win_v = v[i - 24 : i]
        std_v = np.std(win_v)
        vol_z[i] = (v[i] - np.mean(win_v)) / std_v if std_v > 1e-12 else 0.0

    # Strictly causal completed 4h EMA-20 and EMA-50 (updated only when a 4h bucket closes)
    ema20_4h = np.full(n, np.nan)
    ema50_4h = np.full(n, np.nan)
    slope_4h = np.zeros(n)
    buckets = (ts // (4 * 3600_000)).astype(np.int64)
    closed_4h: List[float] = []
    cur_e20 = np.nan
    cur_e50 = np.nan
    prev_e50 = np.nan
    a20, a50 = 2.0 / 21.0, 2.0 / 51.0

    for i in range(1, n):
        if buckets[i] != buckets[i - 1]:
            close_4h = c[i - 1]
            closed_4h.append(close_4h)
            if len(closed_4h) == 20:
                cur_e20 = float(np.mean(closed_4h))
            elif len(closed_4h) > 20:
                cur_e20 = a20 * close_4h + (1.0 - a20) * cur_e20
            if len(closed_4h) == 50:
                cur_e50 = float(np.mean(closed_4h))
                prev_e50 = cur_e50
            elif len(closed_4h) > 50:
                prev_e50 = cur_e50
                cur_e50 = a50 * close_4h + (1.0 - a50) * cur_e50
        ema20_4h[i] = cur_e20
        ema50_4h[i] = cur_e50
        if not np.isnan(cur_e50) and not np.isnan(prev_e50) and prev_e50 > 0:
            slope_4h[i] = (cur_e50 - prev_e50) / prev_e50

    return {
        "ts": ts, "o": o, "h": h, "l": l, "c": c, "v": v,
        "atr14": atr14, "atr_pct": atr_pct, "rsi14": rsi14,
        "ema20": ema20, "ema50": ema50, "bb_pos": bb_pos, "vol_z": vol_z,
        "high20": high20, "low20": low20,
        "ema20_4h": ema20_4h, "ema50_4h": ema50_4h, "slope_4h": slope_4h,
    }


@dataclass
class CandidateTrade:
    symbol: str
    entry_ts: float
    exit_ts: float
    direction: int  # +1 long, -1 short
    setup_type: int  # 0=mean_rev, 1=breakout
    features: np.ndarray
    raw_ret: float
    exit_kind: str  # TP, SL, TIME
    net_ret_spot: float
    net_ret_perp: float
    win_label_spot: float
    win_label_perp: float


def simulate_net_return(raw_ret: float, exit_kind: str, mode: str) -> float:
    if mode == "SPOT":
        # Revolut X: 0% maker entry/TP (+2bps rounding/adverse), 0.09% taker SL + 5bps slip
        entry_cost = 0.0002
        if exit_kind == "TP":
            exit_cost = 0.0000
        elif exit_kind == "SL":
            exit_cost = 0.0009 + 0.0005
        else:
            exit_cost = 0.0009 + 0.0003
    else:
        # Hyperliquid perps: 0.015% maker entry/TP (+1bp), 0.045% taker SL + 3bps slip
        entry_cost = 0.00015 + 0.0001
        if exit_kind == "TP":
            exit_cost = 0.00015
        elif exit_kind == "SL":
            exit_cost = 0.00045 + 0.0003
        else:
            exit_cost = 0.00045 + 0.0002
    return raw_ret - entry_cost - exit_cost


def generate_trades(symbol: str, ind: Dict[str, np.ndarray]) -> List[CandidateTrade]:
    ts, o, h, l, c = ind["ts"], ind["o"], ind["h"], ind["l"], ind["c"]
    atr14, atr_pct, rsi = ind["atr14"], ind["atr_pct"], ind["rsi14"]
    ema20, ema50, bb, vz = ind["ema20"], ind["ema50"], ind["bb_pos"], ind["vol_z"]
    h20, l20 = ind["high20"], ind["low20"]
    e20_4h, e50_4h, s_4h = ind["ema20_4h"], ind["ema50_4h"], ind["slope_4h"]

    trades: List[CandidateTrade] = []
    n = len(c)

    for i in range(220, n - MAX_HOLD_BARS - 2):
        if np.isnan(e50_4h[i]) or np.isnan(atr14[i]) or atr_pct[i] < 0.0035:
            continue  # Skip dead chop (<35bps hourly ATR)

        bull_4h = c[i] > e50_4h[i] and e20_4h[i] > e50_4h[i]
        bear_4h = c[i] < e50_4h[i] and e20_4h[i] < e50_4h[i]

        direction = 0
        setup_type = -1

        # Long setups in 4h bull regime (or deep oversold bounce)
        if bull_4h and rsi[i - 1] < 43.0 and rsi[i] > rsi[i - 1] and c[i] > c[i - 1]:
            direction, setup_type = 1, 0  # Mean-reversion pullback in uptrend
        elif bull_4h and c[i] > h20[i] and rsi[i] < 72.0:
            direction, setup_type = 1, 1  # Trend breakout
        elif not bull_4h and rsi[i - 1] < 27.0 and rsi[i] > rsi[i - 1] and c[i] > c[i - 1]:
            direction, setup_type = 1, 0  # Deep capitulation bounce
        # Short setups in 4h bear regime
        elif bear_4h and rsi[i - 1] > 57.0 and rsi[i] < rsi[i - 1] and c[i] < c[i - 1]:
            direction, setup_type = -1, 0  # Mean-reversion fade in downtrend
        elif bear_4h and c[i] < l20[i] and rsi[i] > 28.0:
            direction, setup_type = -1, 1  # Trend breakdown

        if direction == 0:
            continue

        # Strictly causal entry on next bar open
        entry_idx = i + 1
        entry_p = o[entry_idx]
        sl_dist = SL_ATR_MULT * atr14[i]
        tp_dist = TP_ATR_MULT * atr14[i]

        sl_p = entry_p - sl_dist if direction == 1 else entry_p + sl_dist
        tp_p = entry_p + tp_dist if direction == 1 else entry_p - tp_dist

        exit_idx = min(entry_idx + MAX_HOLD_BARS, n - 1)
        exit_p = c[exit_idx]
        exit_kind = "TIME"

        for j in range(entry_idx, exit_idx + 1):
            if direction == 1:
                if l[j] <= sl_p:
                    exit_idx, exit_p, exit_kind = j, sl_p, "SL"
                    break
                if h[j] >= tp_p:
                    exit_idx, exit_p, exit_kind = j, tp_p, "TP"
                    break
            else:
                if h[j] >= sl_p:
                    exit_idx, exit_p, exit_kind = j, sl_p, "SL"
                    break
                if l[j] <= tp_p:
                    exit_idx, exit_p, exit_kind = j, tp_p, "TP"
                    break

        raw_ret = direction * (exit_p - entry_p) / entry_p
        net_spot = simulate_net_return(raw_ret, exit_kind, "SPOT")
        net_perp = simulate_net_return(raw_ret, exit_kind, "PERP")

        hour = (int(ts[i] // 3600_000)) % 24
        mom3 = (c[i] - c[i - 3]) / c[i - 3]
        mom12 = (c[i] - c[i - 12]) / c[i - 12]
        feats = np.array([
            rsi[i] / 100.0,
            (rsi[i] - rsi[i - 1]) / 20.0,
            (c[i] - ema20[i]) / max(atr14[i], 1e-9),
            (c[i] - ema50[i]) / max(atr14[i], 1e-9),
            (c[i] - e50_4h[i]) / max(atr14[i], 1e-9),
            (e20_4h[i] - e50_4h[i]) / max(atr14[i], 1e-9),
            s_4h[i] * 100.0,
            atr_pct[i] * 100.0,
            np.clip(bb[i], -1.0, 2.0),
            np.clip(vz[i], -3.0, 5.0),
            mom3 * 100.0,
            mom12 * 100.0,
            float(direction),
            float(setup_type),
            math.sin(2.0 * math.pi * hour / 24.0),
            math.cos(2.0 * math.pi * hour / 24.0),
        ], dtype=np.float32)

        trades.append(CandidateTrade(
            symbol=symbol,
            entry_ts=ts[entry_idx],
            exit_ts=ts[exit_idx],
            direction=direction,
            setup_type=setup_type,
            features=feats,
            raw_ret=raw_ret,
            exit_kind=exit_kind,
            net_ret_spot=net_spot,
            net_ret_perp=net_perp,
            win_label_spot=1.0 if net_spot > 0 else 0.0,
            win_label_perp=1.0 if net_perp > 0 else 0.0,
        ))
    return trades


class MetaLabelNet(nn.Module):
    def __init__(self, in_dim: int):
        super().__init__()
        self.net = nn.Sequential(
            nn.Linear(in_dim, 64),
            nn.LayerNorm(64),
            nn.SiLU(),
            nn.Dropout(0.25),
            nn.Linear(64, 32),
            nn.LayerNorm(32),
            nn.SiLU(),
            nn.Dropout(0.20),
            nn.Linear(32, 1),
        )

    def forward(self, x):
        return self.net(x).squeeze(-1)


def train_and_score(trades: List[CandidateTrade], mode: str) -> Tuple[List[CandidateTrade], np.ndarray]:
    filtered = [t for t in trades if (mode == "PERP" or t.direction == 1)]
    filtered.sort(key=lambda t: t.entry_ts)
    split = int(len(filtered) * 0.70)
    train_t, test_t = filtered[:split], filtered[split:]

    X_tr = np.stack([t.features for t in train_t])
    y_tr = np.array([t.win_label_spot if mode == "SPOT" else t.win_label_perp for t in train_t], dtype=np.float32)
    X_te = np.stack([t.features for t in test_t])

    # Strictly train-only standardization (zero OOS leakage)
    mu = X_tr.mean(axis=0, keepdims=True)
    sd = X_tr.std(axis=0, keepdims=True) + 1e-6
    X_tr_n = torch.tensor((X_tr - mu) / sd, dtype=torch.float32)
    y_tr_t = torch.tensor(y_tr, dtype=torch.float32)
    X_te_n = torch.tensor((X_te - mu) / sd, dtype=torch.float32)

    model = MetaLabelNet(X_tr.shape[1])
    opt = torch.optim.AdamW(model.parameters(), lr=1e-3, weight_decay=1e-2)
    pos_weight = torch.tensor([(len(y_tr) - y_tr.sum()) / max(y_tr.sum(), 1.0)], dtype=torch.float32)
    loss_fn = nn.BCEWithLogitsLoss(pos_weight=pos_weight)

    model.train()
    for _ in range(120):
        opt.zero_grad()
        loss = loss_fn(model(X_tr_n), y_tr_t)
        loss.backward()
        torch.nn.utils.clip_grad_norm_(model.parameters(), 1.0)
        opt.step()

    model.eval()
    with torch.no_grad():
        probs = torch.sigmoid(model(X_te_n)).numpy()
    return test_t, probs


def eval_single_slot(test_t: List[CandidateTrade], probs: np.ndarray, mode: str, thresh: float) -> Dict[str, float]:
    """Enforce Lever #2: single concentrated slot ($45 on $50.72), pick highest P(win) when flat."""
    by_ts: Dict[float, List[Tuple[CandidateTrade, float]]] = {}
    for t, p in zip(test_t, probs):
        if p >= thresh:
            by_ts.setdefault(t.entry_ts, []).append((t, float(p)))

    busy_until = 0.0
    taken_rets = []
    tp_n = sl_n = time_n = 0
    for ts_key in sorted(by_ts.keys()):
        if ts_key < busy_until:
            continue
        best_t, _ = max(by_ts[ts_key], key=lambda item: item[1])
        r = best_t.net_ret_spot if mode == "SPOT" else best_t.net_ret_perp
        taken_rets.append(r)
        busy_until = best_t.exit_ts
        if best_t.exit_kind == "TP":
            tp_n += 1
        elif best_t.exit_kind == "SL":
            sl_n += 1
        else:
            time_n += 1

    oos_days = max((test_t[-1].exit_ts - test_t[0].entry_ts) / (86400_000.0), 1.0)
    if not taken_rets:
        return {"n": 0, "wr": 0, "bps": 0, "sharpe": 0, "dd": 0, "usd50_4w": 0, "usd1k_4w": 0, "tp": 0, "sl": 0}

    arr = np.array(taken_rets)
    wr = float(np.mean(arr > 0) * 100.0)
    avg_bps = float(np.mean(arr) * 10_000.0)
    std = float(np.std(arr))
    trades_per_yr = len(arr) * (365.0 / oos_days)
    sharpe = (float(np.mean(arr)) / std) * math.sqrt(trades_per_yr) if std > 1e-12 else 0.0

    # Compounded equity curve on 88.7% capital deployment ($45 / $50.72)
    eq = np.cumprod(1.0 + 0.887 * arr)
    peak = np.maximum.accumulate(eq)
    max_dd = float(np.max((peak - eq) / peak) * 100.0)
    total_ret = float(eq[-1] - 1.0)
    ret_4w = (1.0 + total_ret) ** (28.0 / oos_days) - 1.0

    return {
        "n": len(arr), "wr": wr, "bps": avg_bps, "sharpe": sharpe, "dd": max_dd,
        "usd50_4w": 50.72 * ret_4w, "usd1k_4w": 1000.0 * ret_4w, "tp": tp_n, "sl": sl_n,
        "oos_days": oos_days,
    }


def main():
    all_trades: List[CandidateTrade] = []
    for sym in SYMBOLS:
        print(f"[FETCH] {sym} ({DAYS_BACK}d 1h OHLCV)...", flush=True)
        ohlcv = fetch_klines_1h(sym, DAYS_BACK)
        ind = compute_indicators(ohlcv)
        t_list = generate_trades(sym, ind)
        print(f"  -> {len(ohlcv)} bars | {len(t_list)} candidate setups", flush=True)
        all_trades.extend(t_list)

    print("\n================ STRICT OUT-OF-SAMPLE RESULTS (LAST 30% / ~3.5 MONTHS) ================")
    for mode, label in [("SPOT", "REVOLUT X SPOT (Long-Only, 0%/0.09% + slip)"),
                        ("PERP", "TWO-WAY PERPS (Long+Short, 0.015%/0.045% + slip)")]:
        test_t, probs = train_and_score(all_trades, mode)
        print(f"\n--- {label} ---")
        print(f"{'Gate':<16} | {'Trades':>6} | {'TP/SL':>7} | {'WR%':>5} | {'Edge(bps)':>9} | {'Sharpe':>6} | {'MaxDD%':>6} | {'4w@$50':>8} | {'4w@$1k':>9}")
        print("-" * 98)
        for name, th in [("Raw Base (0.00)", 0.00), ("Meta >= 0.50", 0.50), ("Meta >= 0.55", 0.55), ("Meta >= 0.60", 0.60)]:
            m = eval_single_slot(test_t, probs, mode, th)
            print(
                f"{name:<16} | {m['n']:>6} | {m['tp']:>3}/{m['sl']:<3} | {m['wr']:>5.1f} | "
                f"{m['bps']:>+9.1f} | {m['sharpe']:>6.2f} | {m['dd']:>6.2f} | "
                f"{m['usd50_4w']:>+8.2f} | {m['usd1k_4w']:>+9.2f}"
            )


if __name__ == "__main__":
    main()