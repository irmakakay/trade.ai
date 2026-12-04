"""
Offline 12-Month Walk-Forward PyTorch Meta-Labeler + Live Causal Scorer for quant-core.
- CLI training mode: `python3 meta_labeler.py --train`
- Live worker mode: `score_live_candidates(symbols, profile_key)`
"""
import argparse
import json
import math
import os
import sys
import time
import urllib.request
from dataclasses import dataclass
from pathlib import Path
from typing import Dict, List, Optional, Tuple

import numpy as np
import torch
import torch.nn as nn

SYMBOLS = ["BTCUSDT", "ETHUSDT", "SOLUSDT"]
DAYS_BACK = 365
SL_ATR_MULT = 1.5
TP_ATR_MULT = 2.5
MAX_HOLD_BARS = 24
ARTIFACT_PATH = Path(os.getenv("NN_CHECKPOINT_BACKUP_DIR", "/worker/checkpoints")) / "meta_labeler_spot.pt"

_LIVE_OHLCV_CACHE: Dict[str, Tuple[float, np.ndarray]] = {}
_LOADED_MODEL_CACHE: Optional[Tuple[nn.Module, np.ndarray, np.ndarray, dict]] = None


class MetaLabelNet(nn.Module):
    def __init__(self, in_dim: int = 16):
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


def fetch_klines_1h(symbol: str, days: int = DAYS_BACK, limit_only: Optional[int] = None) -> np.ndarray:
    hosts = ["https://data-api.binance.vision", "https://api.binance.com"]
    if limit_only is not None:
        for host in hosts:
            url = f"{host}/api/v3/klines?symbol={symbol}&interval=1h&limit={limit_only}"
            try:
                req = urllib.request.Request(url, headers={"User-Agent": "quant-core-meta/2.0"})
                with urllib.request.urlopen(req, timeout=8) as resp:
                    batch = json.loads(resp.read().decode("utf-8"))
                rows = [[float(k[0]), float(k[1]), float(k[2]), float(k[3]), float(k[4]), float(k[5])] for k in batch]
                if rows:
                    arr = np.array(rows, dtype=np.float64)
                    _, idx = np.unique(arr[:, 0], return_index=True)
                    return arr[idx]
            except Exception:
                continue
        return np.empty((0, 6), dtype=np.float64)

    now_ms = int(time.time() * 1000)
    cursor = now_ms - days * 24 * 3600 * 1000
    rows = []
    while cursor < now_ms - 3600_000:
        batch = None
        for host in hosts:
            url = f"{host}/api/v3/klines?symbol={symbol}&interval=1h&startTime={cursor}&limit=1000"
            try:
                req = urllib.request.Request(url, headers={"User-Agent": "quant-core-meta/2.0"})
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
        cursor = last_ts + 3600_000

    if not rows:
        sys.exit(f"[FAIL] Could not fetch Binance 1h klines for {symbol}")
    arr = np.array(rows, dtype=np.float64)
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

    tr = np.zeros(n)
    tr[0] = h[0] - l[0]
    for i in range(1, n):
        tr[i] = max(h[i] - l[i], abs(h[i] - c[i - 1]), abs(l[i] - c[i - 1]))
    atr14 = ema(tr, 14)
    atr_pct = atr14 / np.maximum(c, 1e-9)

    diff = np.diff(c, prepend=c[0])
    gain = np.where(diff > 0, diff, 0.0)
    loss = np.where(diff < 0, -diff, 0.0)
    avg_gain = ema(gain, 14)
    avg_loss = ema(loss, 14)
    rs = avg_gain / np.maximum(avg_loss, 1e-12)
    rsi14 = 100.0 - (100.0 / (1.0 + rs))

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

    ema20_4h = np.full(n, np.nan)
    ema50_4h = np.full(n, np.nan)
    slope_4h = np.zeros(n)
    buckets = (ts // (4 * 3600_000)).astype(np.int64)
    closed_4h: List[float] = []
    cur_e20 = cur_e50 = prev_e50 = np.nan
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


def extract_features(ind: Dict[str, np.ndarray], i: int, direction: int, setup_type: int) -> np.ndarray:
    ts, c = ind["ts"], ind["c"]
    atr14, atr_pct, rsi = ind["atr14"], ind["atr_pct"], ind["rsi14"]
    ema20, ema50, bb, vz = ind["ema20"], ind["ema50"], ind["bb_pos"], ind["vol_z"]
    e20_4h, e50_4h, s_4h = ind["ema20_4h"], ind["ema50_4h"], ind["slope_4h"]
    hour = (int(ts[i] // 3600_000)) % 24
    mom3 = (c[i] - c[i - 3]) / c[i - 3]
    mom12 = (c[i] - c[i - 12]) / c[i - 12]
    return np.array([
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


@dataclass
class CandidateTrade:
    symbol: str
    entry_ts: float
    exit_ts: float
    direction: int
    setup_type: int
    features: np.ndarray
    exit_kind: str
    net_ret_spot: float
    net_ret_perp: float
    win_label_spot: float
    win_label_perp: float


def simulate_net_return(raw_ret: float, exit_kind: str, mode: str) -> float:
    if mode == "SPOT":
        entry_cost = 0.0002
        exit_cost = 0.0000 if exit_kind == "TP" else (0.0014 if exit_kind == "SL" else 0.0012)
    else:
        entry_cost = 0.00025
        exit_cost = 0.00015 if exit_kind == "TP" else (0.00075 if exit_kind == "SL" else 0.00065)
    return raw_ret - entry_cost - exit_cost


def generate_trades(symbol: str, ind: Dict[str, np.ndarray]) -> List[CandidateTrade]:
    ts, o, h, l, c = ind["ts"], ind["o"], ind["h"], ind["l"], ind["c"]
    atr14, atr_pct, rsi = ind["atr14"], ind["atr_pct"], ind["rsi14"]
    h20, l20 = ind["high20"], ind["low20"]
    e20_4h, e50_4h = ind["ema20_4h"], ind["ema50_4h"]

    trades: List[CandidateTrade] = []
    n = len(c)

    for i in range(220, n - MAX_HOLD_BARS - 2):
        if np.isnan(e50_4h[i]) or np.isnan(atr14[i]) or atr_pct[i] < 0.0035:
            continue

        bull_4h = c[i] > e50_4h[i] and e20_4h[i] > e50_4h[i]
        bear_4h = c[i] < e50_4h[i] and e20_4h[i] < e50_4h[i]

        direction = 0
        setup_type = -1
        if bull_4h and rsi[i - 1] < 44.0 and rsi[i] > rsi[i - 1] and c[i] > c[i - 1]:
            direction, setup_type = 1, 0
        elif bull_4h and c[i] > h20[i] and rsi[i] < 72.0:
            direction, setup_type = 1, 1
        elif not bull_4h and rsi[i - 1] < 27.0 and rsi[i] > rsi[i - 1] and c[i] > c[i - 1]:
            direction, setup_type = 1, 0
        elif bear_4h and rsi[i - 1] > 56.0 and rsi[i] < rsi[i - 1] and c[i] < c[i - 1]:
            direction, setup_type = -1, 0
        elif bear_4h and c[i] < l20[i] and rsi[i] > 28.0:
            direction, setup_type = -1, 1

        if direction == 0:
            continue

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
        feats = extract_features(ind, i, direction, setup_type)
        trades.append(CandidateTrade(
            symbol=symbol, entry_ts=ts[entry_idx], exit_ts=ts[exit_idx],
            direction=direction, setup_type=setup_type, features=feats,
            exit_kind=exit_kind, net_ret_spot=net_spot, net_ret_perp=net_perp,
            win_label_spot=1.0 if net_spot > 0 else 0.0,
            win_label_perp=1.0 if net_perp > 0 else 0.0,
        ))
    return trades


def train_and_eval(all_trades: List[CandidateTrade], mode: str):
    torch.manual_seed(42)
    np.random.seed(42)
    filtered = [t for t in all_trades if (mode == "PERP" or t.direction == 1)]
    filtered.sort(key=lambda t: t.entry_ts)
    split = int(len(filtered) * 0.70)
    train_t, test_t = filtered[:split], filtered[split:]

    X_tr = np.stack([t.features for t in train_t])
    y_tr = np.array([t.win_label_spot if mode == "SPOT" else t.win_label_perp for t in train_t], dtype=np.float32)
    X_te = np.stack([t.features for t in test_t])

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
    return model, mu, sd, test_t, probs


def eval_single_slot(test_t: List[CandidateTrade], probs: np.ndarray, mode: str, thresh: float) -> Dict[str, float]:
    by_ts: Dict[float, List[Tuple[CandidateTrade, float]]] = {}
    for t, p in zip(test_t, probs):
        if p >= thresh:
            by_ts.setdefault(t.entry_ts, []).append((t, float(p)))

    busy_until = 0.0
    taken_rets = []
    tp_n = sl_n = 0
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

    oos_days = max((test_t[-1].exit_ts - test_t[0].entry_ts) / 86400_000.0, 1.0)
    if not taken_rets:
        return {"n": 0, "wr": 0, "bps": 0, "sharpe": 0, "dd": 0, "usd50_4w": 0, "usd1k_4w": 0, "tp": 0, "sl": 0}

    arr = np.array(taken_rets)
    wr = float(np.mean(arr > 0) * 100.0)
    avg_bps = float(np.mean(arr) * 10_000.0)
    std = float(np.std(arr))
    sharpe = (float(np.mean(arr)) / std) * math.sqrt(len(arr) * (365.0 / oos_days)) if std > 1e-12 else 0.0

    eq = np.cumprod(1.0 + 0.887 * arr)
    peak = np.maximum.accumulate(eq)
    max_dd = float(np.max((peak - eq) / peak) * 100.0)
    total_ret = float(eq[-1] - 1.0)
    ret_4w = (1.0 + total_ret) ** (28.0 / oos_days) - 1.0

    return {
        "n": len(arr), "wr": wr, "bps": avg_bps, "sharpe": sharpe, "dd": max_dd,
        "usd50_4w": 50.72 * ret_4w, "usd1k_4w": 1000.0 * ret_4w, "tp": tp_n, "sl": sl_n,
    }


def _load_live_artifact():
    global _LOADED_MODEL_CACHE
    if _LOADED_MODEL_CACHE is not None:
        return _LOADED_MODEL_CACHE
    if not ARTIFACT_PATH.exists():
        return None
    bundle = torch.load(ARTIFACT_PATH, map_location="cpu", weights_only=False)
    model = MetaLabelNet(16)
    model.load_state_dict(bundle["state_dict"])
    model.eval()
    _LOADED_MODEL_CACHE = (model, bundle["mu"], bundle["sd"], bundle.get("oos_summary", {}))
    return _LOADED_MODEL_CACHE


def score_live_candidates(symbols: List[str], profile_key: str) -> Optional[dict]:
    loaded = _load_live_artifact()
    if loaded is None:
        return None
    model, mu, sd, oos_summary = loaded
    now = time.time()
    setup_type = 1 if "BREAKOUT" in profile_key.upper() else 0

    scored: List[Tuple[str, float, float, str]] = []
    for sym in symbols:
        cached = _LIVE_OHLCV_CACHE.get(sym)
        if cached is not None and (now - cached[0]) < 300.0:
            ohlcv = cached[1]
        else:
            ohlcv = fetch_klines_1h(sym, limit_only=300)
            if len(ohlcv) >= 220:
                _LIVE_OHLCV_CACHE[sym] = (now, ohlcv)

        if len(ohlcv) < 220:
            scored.append((sym, 0.25, 0.0, "WARMING"))
            continue

        ind = compute_indicators(ohlcv)
        i = len(ohlcv) - 2  # Strictly last completed 1h candle
        if np.isnan(ind["ema50_4h"][i]) or np.isnan(ind["atr14"][i]):
            scored.append((sym, 0.25, 0.0, "WARMING"))
            continue

        bull_4h = bool(ind["c"][i] > ind["ema50_4h"][i] and ind["ema20_4h"][i] > ind["ema50_4h"][i])
        rsi = float(ind["rsi14"][i])
        atr_bps = float(ind["atr_pct"][i] * 10_000.0)
        regime = "BULL_4H" if bull_4h else ("OVERSOLD_4H" if rsi < 28.0 else "BEAR_4H")

        feats = extract_features(ind, i, 1, setup_type)
        x = torch.tensor((feats[None, :] - mu) / sd, dtype=torch.float32)
        with torch.no_grad():
            prob = float(torch.sigmoid(model(x)).item())

        # Dampen spot long probability when 4h trend is bearish and not deeply oversold
        if regime == "BEAR_4H":
            prob = round(prob * 0.55, 4)

        # Expected net edge (bps): P(win) * 2.5 ATR - (1 - P(win)) * (1.5 ATR + 14 bps friction)
        expected_bps = prob * (TP_ATR_MULT * atr_bps) - (1.0 - prob) * (SL_ATR_MULT * atr_bps + 14.0)
        scored.append((sym, round(prob, 4), round(expected_bps, 2), regime))

    scored.sort(key=lambda item: (item[1], item[2]), reverse=True)
    best_sym, best_prob, best_edge, best_regime = scored[0]
    return {
        "best_symbol": best_sym,
        "confidence": best_prob,
        "expected_edge_bps": max(0.0, best_edge),
        "regime": best_regime,
        "ranked_symbols": [s[0] for s in scored],
        "oos_summary": oos_summary,
    }


def run_offline_training():
    all_trades: List[CandidateTrade] = []
    for sym in SYMBOLS:
        print(f"[META-TRAIN] Fetching {DAYS_BACK}d 1h OHLCV for {sym}...", flush=True)
        ohlcv = fetch_klines_1h(sym, DAYS_BACK)
        ind = compute_indicators(ohlcv)
        t_list = generate_trades(sym, ind)
        print(f"  -> {len(ohlcv)} bars | {len(t_list)} candidate setups", flush=True)
        all_trades.extend(t_list)

    print("\n================ STRICT OUT-OF-SAMPLE RESULTS (LAST 30% / ~3.5 MONTHS) ================")
    spot_saved = None
    for mode, label in [("SPOT", "REVOLUT X SPOT (Long-Only, $45 Single Slot, 0%/0.09% + slip)"),
                        ("PERP", "TWO-WAY PERPS  (Long+Short, $45 Single Slot, 0.015%/0.045% + slip)")]:
        model, mu, sd, test_t, probs = train_and_eval(all_trades, mode)
        print(f"\n--- {label} ---")
        print(f"{'Gate':<16} | {'Trades':>6} | {'TP/SL':>7} | {'WR%':>5} | {'Edge(bps)':>9} | {'Sharpe':>6} | {'MaxDD%':>6} | {'4w@$50':>8} | {'4w@$1k':>9}")
        print("-" * 98)
        best_metrics = None
        for name, th in [("Raw Base (0.00)", 0.00), ("Meta >= 0.50", 0.50), ("Meta >= 0.55", 0.55), ("Meta >= 0.60", 0.60)]:
            m = eval_single_slot(test_t, probs, mode, th)
            if th == 0.55:
                best_metrics = m
            print(
                f"{name:<16} | {m['n']:>6} | {m['tp']:>3}/{m['sl']:<3} | {m['wr']:>5.1f} | "
                f"{m['bps']:>+9.1f} | {m['sharpe']:>6.2f} | {m['dd']:>6.2f} | "
                f"{m['usd50_4w']:>+8.2f} | {m['usd1k_4w']:>+9.2f}"
            )
        if mode == "SPOT":
            spot_saved = (model, mu, sd, best_metrics or {})

    if spot_saved is not None:
        model, mu, sd, oos_sum = spot_saved
        ARTIFACT_PATH.parent.mkdir(parents=True, exist_ok=True)
        torch.save({
            "state_dict": model.state_dict(),
            "mu": mu,
            "sd": sd,
            "oos_summary": oos_sum,
            "trained_at_utc": time.time(),
        }, ARTIFACT_PATH)
        print(f"\n[META-TRAIN] Saved frozen spot MetaLabelNet artifact -> {ARTIFACT_PATH}", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--train", action="store_true")
    args = parser.parse_args()
    if args.train:
        run_offline_training()
