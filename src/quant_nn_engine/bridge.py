import os
from typing import Dict, List, Optional, Tuple
import numpy as np
import torch
from contracts import (
    AssetMoveForecast,
    ForecastPackage,
    ReplicaHistoryRecord,
    StrategyHyperparams,
    TradeActionType,
)
from data.indicators import compute_canonical_pattern_priors
from evolution.empirical_gradient import compute_replica_fitness, evolve_base_strategy_from_histories
from evolution.jitter_pool import build_antithetic_jitter_pool
from models.loss import DifferentiableNavSharpeLoss
from models.network import PortfolioConditionedQuantNet


class QuantBrainBridge:
    """
    High-level facade connecting `quant_nn_worker` task loop to `quant_nn_engine`.
    Performs online gradient updates on completed K-replica episodes during RECALCULATE_POOL
    using strictly empirical (no uptime/maturity inflation) confidence targets.
    """
    def __init__(self, confidence_threshold: float = 0.75, hidden_dim: int = 128):
        self.confidence_threshold = confidence_threshold
        self.model = PortfolioConditionedQuantNet(hidden_dim=hidden_dim)
        self.optimizer = torch.optim.AdamW(self.model.parameters(), lr=4e-3, weight_decay=1e-4)
        self.loss_fn = DifferentiableNavSharpeLoss()
        self.generation_count: int = 0
        self.generation_by_profile: Dict[str, int] = {}

    def train_step_on_candles(
        self,
        ohlcv_window: np.ndarray,
        portfolio_vec: np.ndarray,
        risk_dial_r: float,
        future_return: float,
    ) -> Tuple[float, float]:
        self.model.train()
        priors = compute_canonical_pattern_priors(ohlcv_window)
        m_tensor = torch.tensor(priors, dtype=torch.float32).unsqueeze(0)
        p_tensor = torch.tensor(portfolio_vec, dtype=torch.float32).unsqueeze(0)
        r_tensor = torch.tensor([[risk_dial_r]], dtype=torch.float32)
        fut_tensor = torch.tensor([future_return], dtype=torch.float32)

        self.optimizer.zero_grad()
        out = self.model(m_tensor, p_tensor, r_tensor)
        loss = self.loss_fn(out, fut_tensor)
        loss.backward()
        self.optimizer.step()

        return float(loss.item()), float(out["confidence_score"].item())

    def train_on_generation_histories(
        self,
        histories: List[ReplicaHistoryRecord],
        risk_dial_r: float,
        profile_key: str = "DEFAULT",
        epochs: int = 6,
    ) -> float:
        """
        Runs online PyTorch gradient updates over the completed K-replica batch.
        Confidence targets are calibrated strictly from empirical Sharpe, net PnL, and drawdown.
        """
        if not histories:
            return 0.0

        self.generation_count += 1
        gen_num = self.generation_by_profile.get(profile_key, 0) + 1
        self.generation_by_profile[profile_key] = gen_num

        # Skip flat/chop episodes so sitting out low-volatility noise never drags confidence down
        active_histories = [
            h for h in histories
            if abs(h.realized_pnl_usdt) > 1e-8 or abs(h.sharpe_estimate) > 1e-6
        ]
        if not active_histories:
            return 0.0

        self.model.train()
        batch_size = len(active_histories)

        m_batch = np.zeros((batch_size, 32, 10), dtype=np.float32)
        p_batch = np.zeros((batch_size, 6), dtype=np.float32)
        returns_list = []
        conf_targets = []

        for i, h in enumerate(active_histories):
            norm_pnl = float(np.tanh(h.realized_pnl_usdt / 25.0))
            sharpe_clipped = float(np.clip(h.sharpe_estimate / 3.0, -1.0, 1.0))
            m_batch[i, :, 0] = norm_pnl
            m_batch[i, :, 1] = sharpe_clipped
            m_batch[i, :, 2] = float(h.max_drawdown_pct)

            p_batch[i] = [
                0.5,
                0.5,
                float(h.max_drawdown_pct),
                float(np.clip(0.5 + norm_pnl * 0.3, 0.0, 1.0)),
                1.0,
                risk_dial_r,
            ]
            eff_ret = norm_pnl if abs(norm_pnl) > 1e-4 else (0.005 if h.sharpe_estimate > 0 else -0.005)
            returns_list.append(eff_ret)

            # Purely empirical confidence target on executed trades (zero uptime inflation)
            if h.realized_pnl_usdt > 0:
                sharpe_term = float(np.clip(h.sharpe_estimate, 0.0, 2.5)) * 0.16
                base_target = 0.66 + sharpe_term
            else:
                sharpe_term = float(np.clip(h.sharpe_estimate, -2.0, 0.0)) * 0.10
                base_target = 0.20 + sharpe_term
            dd_pen = float(h.max_drawdown_pct) * 1.5
            emp_conf = float(np.clip(base_target - dd_pen, 0.10, 0.92))
            conf_targets.append(emp_conf)

        m_tensor = torch.tensor(m_batch, dtype=torch.float32)
        p_tensor = torch.tensor(p_batch, dtype=torch.float32)
        r_tensor = torch.full((batch_size, 1), risk_dial_r, dtype=torch.float32)
        fut_tensor = torch.tensor(returns_list, dtype=torch.float32)
        conf_target_tensor = torch.tensor(conf_targets, dtype=torch.float32)

        last_loss = 0.0
        for _ in range(epochs):
            self.optimizer.zero_grad()
            out = self.model(m_tensor, p_tensor, r_tensor)
            loss = self.loss_fn(out, fut_tensor, target_confidence=conf_target_tensor)
            loss.backward()
            torch.nn.utils.clip_grad_norm_(self.model.parameters(), 1.0)
            self.optimizer.step()
            last_loss = float(loss.item())

        return last_loss

    @staticmethod
    def _estimate_vol_bps(ohlcv: Optional[np.ndarray]) -> float:
        if ohlcv is None or ohlcv.ndim != 2 or ohlcv.shape[0] < 4 or ohlcv.shape[1] < 4:
            return 12.0
        highs = np.asarray(ohlcv[:, 1], dtype=np.float64)
        lows = np.asarray(ohlcv[:, 2], dtype=np.float64)
        closes = np.asarray(ohlcv[:, 3], dtype=np.float64)
        valid_mask = closes > 0
        if int(np.sum(valid_mask)) < 4:
            return 12.0

        v_closes = closes[valid_mask]
        v_highs = highs[valid_mask]
        v_lows = lows[valid_mask]
        mean_close = float(np.mean(v_closes))
        if mean_close <= 0.0:
            return 12.0

        # Episode-horizon volatility: max of full high-low window range and sqrt(N)-scaled bar std
        range_bps = float(((np.max(v_highs) - np.min(v_lows)) / mean_close) * 10_000.0)
        rets = np.diff(v_closes) / v_closes[:-1]
        horizon_std_bps = float(np.std(rets) * np.sqrt(len(v_closes)) * 10_000.0)
        est_bps = max(range_bps, horizon_std_bps)
        return float(np.clip(est_bps, 4.0, 60.0))

    @staticmethod
    def _apply_antithetic_spread(
        base_strategy: Dict[str, float],
        replicas: List[Dict],
        spread: float,
    ) -> List[Dict]:
        """
        Widens antithetic exploration across replicas #2..K while keeping replica #1
        as the unperturbed champion, recording exact effective jitter deltas for evolution.
        """
        if spread <= 0.0 or len(replicas) <= 1:
            return replicas

        bounds = {
            "entry_threshold": (0.25, 0.90),
            "stop_loss_atr": (0.60, 3.00),
            "take_profit_rr": (1.10, 4.50),
            "max_slice_claim_pct": (0.10, 0.90),
        }

        updated_replicas: List[Dict] = []
        for rep in replicas:
            rep_copy = dict(rep)
            idx = int(rep_copy.get("replica_index", 1))
            payload = dict(rep_copy.get("strategy_payload", {}))
            deltas = dict(rep_copy.get("jitter_delta", {}))

            if idx == 1:
                for k, base_val in base_strategy.items():
                    lo, hi = bounds.get(k, (0.01, 100.0))
                    clamped = round(min(hi, max(lo, float(base_val))), 4)
                    payload[k] = clamped
                    deltas[k] = 0.0
            else:
                pair_tier = ((idx - 2) // 2) + 1
                sign = 1.0 if (idx % 2 == 0) else -1.0
                s = spread * (1.0 + 0.35 * (pair_tier - 1))
                # Replica #2: earlier entry + wider SL/TP; Replica #3: stricter entry + tighter SL/TP
                raw_deltas = {
                    "entry_threshold": -sign * s,
                    "stop_loss_atr": sign * s,
                    "take_profit_rr": sign * s,
                    "max_slice_claim_pct": sign * (s * 0.5),
                }
                for k, base_val in base_strategy.items():
                    b = float(base_val)
                    d = raw_deltas.get(k, sign * s)
                    lo, hi = bounds.get(k, (0.01, 100.0))
                    new_val = round(min(hi, max(lo, b * (1.0 + d))), 4)
                    payload[k] = new_val
                    deltas[k] = round((new_val - b) / b, 4) if b > 1e-8 else 0.0

            rep_copy["strategy_payload"] = payload
            rep_copy["jitter_delta"] = deltas
            updated_replicas.append(rep_copy)

        return updated_replicas

    def calculate_pool_and_forecast(
        self,
        profile_key: str,
        risk_dial_r: float,
        candidate_symbols: List[str],
        replication_factor: int,
        ohlcv_by_symbol: Optional[Dict[str, np.ndarray]] = None,
        prior_histories: Optional[List[ReplicaHistoryRecord]] = None,
    ) -> Tuple[float, Dict]:
        train_loss = 0.0
        if prior_histories:
            train_loss = self.train_on_generation_histories(prior_histories, risk_dial_r, profile_key=profile_key)

        self.model.eval()
        p_tensor = torch.tensor([[0.5, 0.5, 0.0, 0.55, 1.0, risk_dial_r]], dtype=torch.float32)
        r_tensor = torch.tensor([[risk_dial_r]], dtype=torch.float32)

        asset_forecasts: List[AssetMoveForecast] = []
        base_params_accum = []

        for sym in candidate_symbols:
            candles = ohlcv_by_symbol.get(sym) if ohlcv_by_symbol else None
            if candles is not None:
                priors = compute_canonical_pattern_priors(candles)
            else:
                priors = np.zeros((32, 10), dtype=np.float32)

            m_tensor = torch.tensor(priors, dtype=torch.float32).unsqueeze(0)
            with torch.no_grad():
                out = self.model(m_tensor, p_tensor, r_tensor)

            probs = torch.softmax(out["action_logits"][0], dim=-1).tolist()
            action_idx = int(np.argmax(probs))
            action = [TradeActionType.BUY, TradeActionType.SELL, TradeActionType.HOLD][action_idx]
            conf_i = float(out["confidence_score"][0].item())
            vol_bps = self._estimate_vol_bps(candles)

            asset_forecasts.append(
                AssetMoveForecast(
                    symbol=sym,
                    suitability_score=round(float(out["suitability_score"][0].item()), 4),
                    recommended_action=action,
                    target_slice_pct=round(float(out["target_slice_pct"][0].item()), 4),
                    expected_return_bps=round((probs[0] - probs[1]) * vol_bps * conf_i, 2),
                )
            )
            base_params_accum.append({
                "entry_threshold": float(out["entry_threshold"][0].item()),
                "stop_loss_atr": float(out["stop_loss_atr"][0].item()),
                "take_profit_rr": float(out["take_profit_rr"][0].item()),
                "max_slice_claim_pct": float(out["max_slice_claim_pct"][0].item()),
                "confidence": conf_i,
            })

        avg_base = {
            k: round(float(np.mean([b[k] for b in base_params_accum])), 4)
            for k in ("entry_threshold", "stop_loss_atr", "take_profit_rr", "max_slice_claim_pct")
        }
        confidence = round(float(np.mean([b["confidence"] for b in base_params_accum])), 4)
        _ema_alpha = float(os.getenv("NN_CONFIDENCE_EMA_ALPHA", "1.0"))
        if 0.0 < _ema_alpha < 1.0:
            _ema_map = getattr(self, "_confidence_ema_by_profile", None)
            if _ema_map is None:
                _ema_map = {}
                self._confidence_ema_by_profile = _ema_map
            _pk = (profile_key or "DEFAULT").strip().upper()
            _prev_ema = _ema_map.get(_pk)
            confidence = round(
                confidence if _prev_ema is None else (_ema_alpha * confidence + (1.0 - _ema_alpha) * float(_prev_ema)),
                4,
            )
            _ema_map[_pk] = confidence

        winner_replica = 1
        if prior_histories:
            avg_base, winner_replica = evolve_base_strategy_from_histories(avg_base, prior_histories)

        asset_forecasts.sort(key=lambda f: f.suitability_score, reverse=True)
        ranked_symbols = [f.symbol for f in asset_forecasts]

        replicas = build_antithetic_jitter_pool(
            base_strategy=avg_base,
            ranked_symbols=ranked_symbols,
            replication_factor=replication_factor,
        )
        jitter_spread = float(os.getenv("REPLICA_JITTER_SPREAD", "0.0"))
        if jitter_spread > 0.0:
            replicas = self._apply_antithetic_spread(avg_base, replicas, jitter_spread)

        # Evaluate batch health strictly on executed trades (never dilute Sharpe with flat chop sits)
        active_prior = [
            h for h in (prior_histories or [])
            if abs(h.realized_pnl_usdt) > 1e-8 or abs(h.sharpe_estimate) > 1e-6
        ]
        if active_prior:
            avg_sh = sum(h.sharpe_estimate for h in active_prior) / len(active_prior)
            net_pnl = sum(h.realized_pnl_usdt for h in active_prior)
            histories_healthy = (
                avg_sh >= 0.25
                and net_pnl > 0.0
                and max(h.sharpe_estimate for h in active_prior) >= 0.40
            )
        elif prior_histories:
            histories_healthy = False
        else:
            histories_healthy = True

        forecast_pkg = ForecastPackage(
            profile_key=profile_key,
            risk_dial_r=risk_dial_r,
            confidence_score=confidence,
            is_promoted_for_live=(confidence >= self.confidence_threshold and histories_healthy),
            strategy_params=StrategyHyperparams(**avg_base),
            ranked_symbols=ranked_symbols,
            asset_forecasts=asset_forecasts,
        )

        return confidence, {
            "profile_key": profile_key,
            "generation": self.generation_by_profile.get(profile_key, self.generation_count),
            "train_loss": round(train_loss, 4),
            "winning_prior_replica": winner_replica,
            "is_promoted_for_live": forecast_pkg.is_promoted_for_live,
            "replicas": replicas,
            "forecast": forecast_pkg.model_dump(),
        }
