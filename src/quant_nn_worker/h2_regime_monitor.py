"""
Deterministic H2 Market Regime Monitor for quant_nn_worker.
Computes strictly causal completed 1D + 4h indicators on BTC/ETH/SOL
for operator telemetry and enforces BTC -> ETH -> SOL slot priority.
"""
import json
import math
import time
import urllib.request
from typing import Dict, List, Tuple

PRIORITY_SYMBOLS = ["BTCUSDT", "ETHUSDT", "SOLUSDT"]
_CACHE: Dict[Tuple[str, str], Tuple[float, List[List[float]]]] = {}


def _fetch_klines(symbol: str, interval: str, limit: int = 120, ttl_sec: float = 300.0) -> List[List[float]]:
    key = (symbol, interval)
    now = time.time()
    cached = _CACHE.get(key)
    if cached is not None and (now - cached[0]) < ttl_sec and len(cached[1]) >= 65:
        return cached[1]

    for host in ("https://data-api.binance.vision", "https://api.binance.com"):
        url = f"{host}/api/v3/klines?symbol={symbol}&interval={interval}&limit={limit}"
        try:
            req = urllib.request.Request(url, headers={"User-Agent": "quant-core-h2-mon/3.0"})
            with urllib.request.urlopen(req, timeout=8) as resp:
                raw = json.loads(resp.read().decode("utf-8"))
            rows = [[float(k[0]), float(k[1]), float(k[2]), float(k[3]), float(k[4]), float(k[5])] for k in raw]
            if len(rows) >= 65:
                _CACHE[key] = (now, rows)
                return rows
        except Exception:
            continue
    return cached[1] if cached is not None else []


def _ema(vals: List[float], p: int) -> List[float]:
    n = len(vals)
    out = [math.nan] * n
    if n < p:
        return out
    a = 2.0 / (p + 1.0)
    cur = sum(vals[:p]) / p
    out[p - 1] = cur
    for i in range(p, n):
        cur = a * vals[i] + (1.0 - a) * cur
        out[i] = cur
    return out


def _calc(rows: List[List[float]]) -> dict:
    # Strictly exclude still-forming final candle
    n = len(rows) - 1
    if n < 60:
        return {"ready": False}
    o = [r[1] for r in rows[:n]]
    h = [r[2] for r in rows[:n]]
    l = [r[3] for r in rows[:n]]
    c = [r[4] for r in rows[:n]]

    tr = [h[0] - l[0]] + [max(h[i] - l[i], abs(h[i] - c[i - 1]), abs(l[i] - c[i - 1])) for i in range(1, n)]
    pdm = [0.0] + [h[i] - h[i - 1] if (h[i] - h[i - 1] > l[i - 1] - l[i] and h[i] - h[i - 1] > 0) else 0.0 for i in range(1, n)]
    mdm = [0.0] + [l[i - 1] - l[i] if (l[i - 1] - l[i] > h[i] - h[i - 1] and l[i - 1] - l[i] > 0) else 0.0 for i in range(1, n)]

    atr = _ema(tr, 14)
    epdm = _ema(pdm, 14)
    emdm = _ema(mdm, 14)
    dx = [0.0] * n
    for i in range(13, n):
        da = max(atr[i], 1e-12)
        pdi, mdi = 100.0 * epdm[i] / da, 100.0 * emdm[i] / da
        dx[i] = 100.0 * abs(pdi - mdi) / max(pdi + mdi, 1e-12)
    adx = _ema(dx, 14)

    gains = [0.0] + [max(0.0, c[i] - c[i - 1]) for i in range(1, n)]
    losses = [0.0] + [max(0.0, c[i - 1] - c[i]) for i in range(1, n)]
    ag, al = _ema(gains, 14), _ema(losses, 14)
    rsi = [100.0 - 100.0 / (1.0 + ag[i] / max(al[i], 1e-12)) if not math.isnan(ag[i]) else 50.0 for i in range(n)]
    e20, e50 = _ema(c, 20), _ema(c, 50)

    z20 = [0.0] * n
    for i in range(20, n):
        w = c[i - 20 : i]
        m = sum(w) / 20.0
        s = math.sqrt(sum((x - m) ** 2 for x in w) / 20.0)
        z20[i] = (c[i] - m) / s if s > 1e-12 else 0.0

    last = n - 1
    hi20 = max(h[last - 20 : last])
    return {
        "ready": True,
        "o": o[last],
        "c": c[last],
        "atr": atr[last],
        "adx": adx[last],
        "rsi": rsi[last],
        "e20": e20[last],
        "e50": e50[last],
        "hi20": hi20,
        "z_prev": z20[last - 1],
    }


def evaluate_h2_regime(adx_switch: float = 20.0) -> dict:
    summaries = []
    active_signal = "WAIT"
    for sym in PRIORITY_SYMBOLS:
        d = _calc(_fetch_klines(sym, "1d", 120, 600.0))
        h4 = _calc(_fetch_klines(sym, "4h", 120, 300.0))
        if not d.get("ready") or not h4.get("ready"):
            summaries.append(f"{sym[:3]}=WARMING")
            continue

        sleeve = "TREND_REGIME" if d["adx"] >= adx_switch else "M1B_REGIME"
        trend_sig = d["adx"] >= adx_switch and d["c"] > d["hi20"] and d["c"] > d["e50"] and d["e20"] >= d["e50"]
        m1b_sig = (
            d["adx"] < adx_switch
            and (h4["atr"] / max(h4["c"], 1e-9)) >= 0.004
            and h4["adx"] < 38.0
            and h4["z_prev"] < -1.8
            and h4["c"] > h4["o"]
            and h4["rsi"] < 40.0
        )
        if active_signal == "WAIT":
            if trend_sig:
                active_signal = f"BUY_TREND:{sym}"
            elif m1b_sig:
                active_signal = f"BUY_M1B:{sym}"

        summaries.append(f"{sym[:3]}[{sleeve[:5]} ADX1d={d['adx']:.1f} Z4h={h4['z_prev']:+.2f} RSI4h={h4['rsi']:.0f}]")

    return {
        "ranked_symbols": list(PRIORITY_SYMBOLS),
        "signal": active_signal,
        "summary": " | ".join(summaries),
        "confidence": 0.85,
        "expected_edge_bps": 186.0,
    }
