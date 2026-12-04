import json
import os
from pathlib import Path
from urllib.error import URLError
from urllib.request import urlopen
from uuid import uuid4

import numpy as np
import pika
import psycopg
from psycopg.rows import dict_row

from adapter.queue_consumer import INPUT_QUEUE, OUTPUT_QUEUE, process_single_task
from adapter.schemas import InputTaskMessage, TaskCommandType
from execution_feedback import fetch_execution_reward_adjustment
from meta_labeler import score_live_candidates
from h2_regime_monitor import evaluate_h2_regime
from quant_nn_engine import BrainStateCodec, QuantBrainBridge, ReplicaHistoryRecord

CONFIDENCE_THRESHOLD = float(os.getenv("CONFIDENCE_THRESHOLD", "0.75"))
QUANT_API_URL = os.getenv("QUANT_API_URL", "http://quant-api:8080").rstrip("/")
NN_HIDDEN_DIM = int(os.getenv("NN_HIDDEN_DIM", "128"))
NN_LEARNING_RATE = float(os.getenv("NN_LEARNING_RATE", "0.0005"))
MAX_CHECKPOINTS_RETAINED = int(os.getenv("MAX_CHECKPOINTS_RETAINED", "25"))
MIN_CONSECUTIVE_PROMOTED_GENS = int(os.getenv("MIN_CONSECUTIVE_PROMOTED_GENS", "2"))
NN_CHECKPOINT_BACKUP_DIR = os.getenv("NN_CHECKPOINT_BACKUP_DIR", "/worker/checkpoints")
NN_FREEZE_LIVE_WEIGHTS = os.getenv("NN_FREEZE_LIVE_WEIGHTS", "false").strip().lower() in ("1", "true", "yes")
NN_USE_META_LABELER = os.getenv("NN_USE_META_LABELER", "false").strip().lower() in ("1", "true", "yes")
NN_DISABLE_ONLINE_BACKPROP = os.getenv("NN_DISABLE_ONLINE_BACKPROP", "false").strip().lower() in ("1", "true", "yes")
OOS_CLOSED_TRADES_ONLY = os.getenv("OOS_CLOSED_TRADES_ONLY", "false").strip().lower() in ("1", "true", "yes")
DETERMINISTIC_H2_MODE = os.getenv("DETERMINISTIC_H2_MODE", "false").strip().lower() in ("1", "true", "yes")
H2_ADX_SWITCH = float(os.getenv("H2_ADX_SWITCH", "20.0"))

# Rolling Out-Of-Sample (OOS) promotion gates over recent executed episodes
OOS_LOOKBACK_EPISODES = int(os.getenv("OOS_LOOKBACK_EPISODES", "30"))
MIN_OOS_EPISODES = int(os.getenv("MIN_OOS_EPISODES", "15"))
MIN_OOS_SHARPE = float(os.getenv("MIN_OOS_SHARPE", "0.35"))
MIN_OOS_WIN_RATE = float(os.getenv("MIN_OOS_WIN_RATE", "0.55"))

BRIDGES_BY_PROFILE: dict[str, QuantBrainBridge] = {}
BRIDGE = QuantBrainBridge(confidence_threshold=CONFIDENCE_THRESHOLD, hidden_dim=NN_HIDDEN_DIM)
PROMOTED_STREAK_BY_PROFILE: dict[str, int] = {}
PINNED_PROFILES: set[str] = set()


def get_bridge(profile_key: str) -> QuantBrainBridge:
    key = (profile_key or "DEFAULT").strip().upper()
    bridge = BRIDGES_BY_PROFILE.get(key)
    if bridge is None:
        bridge = QuantBrainBridge(confidence_threshold=CONFIDENCE_THRESHOLD, hidden_dim=NN_HIDDEN_DIM)
        for _pg in bridge.optimizer.param_groups:
            _pg["lr"] = NN_LEARNING_RATE
        BRIDGES_BY_PROFILE[key] = bridge
    return bridge


def get_pg_conn_str() -> str:
    return (
        f"host={os.getenv('POSTGRES_HOST', 'localhost')} "
        f"port={os.getenv('POSTGRES_PORT', '5432')} "
        f"dbname={os.getenv('POSTGRES_DB', 'quantcore')} "
        f"user={os.getenv('POSTGRES_USER', 'quant')} "
        f"password={os.getenv('POSTGRES_PASSWORD', 'quant_secret')}"
    )


def ensure_checkpoint_schema(conn) -> None:
    with conn.cursor() as cur:
        cur.execute(
            """
            ALTER TABLE nn_model_checkpoints
            ADD COLUMN IF NOT EXISTS is_pinned BOOLEAN NOT NULL DEFAULT FALSE;
            """
        )
    conn.commit()


def export_checkpoint_snapshot_to_disk(version_tag: str, raw_bundle: bytes, metadata: dict) -> str | None:
    if not NN_CHECKPOINT_BACKUP_DIR:
        return None
    try:
        out_dir = Path(NN_CHECKPOINT_BACKUP_DIR)
        out_dir.mkdir(parents=True, exist_ok=True)
        safe_tag = "".join(c if (c.isalnum() or c in ("_", "-", ".")) else "_" for c in version_tag)
        bin_path = out_dir / f"{safe_tag}.bin"
        meta_path = out_dir / f"{safe_tag}.meta.json"
        bin_path.write_bytes(raw_bundle)
        meta_path.write_text(json.dumps(metadata, indent=2), encoding="utf-8")
        return str(bin_path)
    except Exception as exc:
        print(f"[NN-STATE-WARN] Disk snapshot skipped for {version_tag}: {exc}", flush=True)
        return None


def try_restore_latest_checkpoint() -> None:
    """Restores the latest pinned -> promoted -> newest valid checkpoint independently per profile."""
    try:
        with psycopg.connect(get_pg_conn_str(), row_factory=dict_row) as conn:
            ensure_checkpoint_schema(conn)
            with conn.cursor() as cur:
                cur.execute(
                    """
                    SELECT DISTINCT ON (regexp_replace(version_tag, '_gen[0-9]+$', ''))
                           regexp_replace(version_tag, '_gen[0-9]+$', '') AS profile_key,
                           model_id, version_tag, weights_blob, confidence_score, is_promoted_live, is_pinned
                    FROM nn_model_checkpoints
                    WHERE weights_blob IS NOT NULL
                      AND octet_length(weights_blob) > 0
                      AND COALESCE((architecture_config->>'hidden_dim')::int, 0) = %s
                    ORDER BY regexp_replace(version_tag, '_gen[0-9]+$', ''),
                             is_pinned DESC,
                             is_promoted_live DESC,
                             created_at DESC;
                    """,
                    (NN_HIDDEN_DIM,),
                )
                rows = cur.fetchall()
                if not rows:
                    print(f"[NN-STATE-LOAD] No existing {NN_HIDDEN_DIM}-dim checkpoints found; starting fresh.", flush=True)
                    return

                for row in rows:
                    prof = str(row["profile_key"] or "DEFAULT").strip().upper()
                    raw_blob = bytes(row["weights_blob"])
                    model, optimizer, meta, restored_conf = BrainStateCodec.load_state_bundle(raw_blob, lr=NN_LEARNING_RATE)
                    if model.hidden_dim != NN_HIDDEN_DIM:
                        continue

                    bridge = get_bridge(prof)
                    bridge.model = model
                    bridge.optimizer = optimizer
                    prev_lr = float(optimizer.param_groups[0].get("lr", NN_LEARNING_RATE)) if optimizer.param_groups else NN_LEARNING_RATE
                    for _pg in optimizer.param_groups:
                        _pg["lr"] = NN_LEARNING_RATE
                    if abs(prev_lr - NN_LEARNING_RATE) > 1e-7:
                        optimizer.state.clear()
                    if row.get("is_pinned"):
                        PINNED_PROFILES.add(prof)
                    if isinstance(meta, dict):
                        bridge.generation_count = int(meta.get("generation_count", bridge.generation_count))
                        gen_by_prof = meta.get("generation_by_profile")
                        if isinstance(gen_by_prof, dict) and prof in gen_by_prof:
                            bridge.generation_by_profile[prof] = int(gen_by_prof[prof])
                        streaks = meta.get("promoted_streak_by_profile")
                        if isinstance(streaks, dict) and prof in streaks:
                            PROMOTED_STREAK_BY_PROFILE[prof] = int(streaks[prof])
                        ema_map = meta.get("confidence_ema_by_profile")
                        if isinstance(ema_map, dict) and prof in ema_map:
                            bridge._confidence_ema_by_profile = {prof: float(ema_map[prof])}

                    print(
                        f"[NN-STATE-LOADED] Profile={prof} | Tag={row['version_tag']} | "
                        f"Size={len(raw_blob)/1024.0:.1f}KB | Conf={restored_conf*100:.1f}% | "
                        f"Pinned={bool(row.get('is_pinned'))} | Promoted={bool(row['is_promoted_live'])} | "
                        f"Gen={bridge.generation_by_profile.get(prof, bridge.generation_count)}",
                        flush=True,
                    )
    except Exception as exc:
        print(f"[NN-STATE-WARN] Checkpoint auto-load skipped ({exc})", flush=True)


def fetch_live_ohlcv_window(candidate_symbols: list[str], limit: int = 32) -> dict[str, np.ndarray]:
    ohlcv_map: dict[str, np.ndarray] = {}
    url = f"{QUANT_API_URL}/api/v1/market/ohlcv-window?limit={limit}"
    try:
        with urlopen(url, timeout=2.0) as resp:
            payload = json.loads(resp.read().decode("utf-8"))
        candles_by_sym = payload.get("candles_by_symbol") or {}
        for sym in candidate_symbols:
            rows = candles_by_sym.get(sym)
            if rows and len(rows) >= 4:
                arr = np.asarray(rows, dtype=np.float32)
                if arr.ndim == 2 and arr.shape[1] == 5:
                    ohlcv_map[sym] = arr
    except (URLError, TimeoutError, ValueError, OSError):
        pass
    return ohlcv_map


def fetch_latest_generation_histories(cur, profile_key: str, limit: int) -> list[ReplicaHistoryRecord]:
    cur.execute(
        """
        SELECT replica_index, jitter_delta, realized_pnl_usdt, max_drawdown_pct, sharpe_estimate
        FROM trading_history
        WHERE profile_key = %s
        ORDER BY completed_at DESC
        LIMIT %s;
        """,
        (profile_key, limit),
    )
    rows = cur.fetchall()
    return [
        ReplicaHistoryRecord(
            replica_index=int(r["replica_index"]),
            jitter_delta=r["jitter_delta"] if isinstance(r["jitter_delta"], dict) else json.loads(r["jitter_delta"]),
            realized_pnl_usdt=float(r["realized_pnl_usdt"]),
            max_drawdown_pct=float(r["max_drawdown_pct"]),
            sharpe_estimate=float(r["sharpe_estimate"]),
        )
        for r in rows
    ]


def fetch_rolling_oos_metrics(cur, profile_key: str, window: int) -> dict[str, float]:
    cur.execute(
        """
        WITH recent_executed AS (
            SELECT realized_pnl_usdt, sharpe_estimate
            FROM trading_history
            WHERE profile_key = %s
              AND (ABS(realized_pnl_usdt) > 0.00000001 OR ABS(sharpe_estimate) > 0.000001)
              AND (%s = FALSE OR executed_moves::text LIKE '%%SELL_%%')
            ORDER BY completed_at DESC
            LIMIT %s
        )
        SELECT
            COUNT(*)::int AS episodes,
            COALESCE(AVG(sharpe_estimate), 0.0)::float AS avg_sharpe,
            COALESCE(SUM(realized_pnl_usdt), 0.0)::float AS net_pnl,
            COALESCE(AVG(CASE WHEN realized_pnl_usdt > 0 THEN 1.0 ELSE 0.0 END), 0.0)::float AS win_rate
        FROM recent_executed;
        """,
        (profile_key, OOS_CLOSED_TRADES_ONLY, window),
    )
    row = cur.fetchone() or {}
    return {
        "episodes": int(row.get("episodes") or 0),
        "avg_sharpe": float(row.get("avg_sharpe") or 0.0),
        "net_pnl": float(row.get("net_pnl") or 0.0),
        "win_rate": float(row.get("win_rate") or 0.0),
    }


def handle_task(task: InputTaskMessage) -> tuple[float, dict]:
    profile_key = task.profile_key.strip().upper()
    bridge = get_bridge(profile_key)

    ohlcv_by_symbol = fetch_live_ohlcv_window(task.candidate_symbols, limit=32)
    exec_stats = fetch_execution_reward_adjustment(get_pg_conn_str(), lookback_minutes=60)
    exec_penalty = float(exec_stats.get("reward_penalty", 0.0))

    saved_log_msg: str | None = None
    snapshot_log_msg: str | None = None

    with psycopg.connect(get_pg_conn_str(), row_factory=dict_row) as conn:
        with conn.cursor() as cur:
            prior_histories = fetch_latest_generation_histories(
                cur, profile_key, task.replication_factor
            )
            oos = fetch_rolling_oos_metrics(cur, profile_key, OOS_LOOKBACK_EPISODES)

            # Frozen-weights canary mode: skip online PyTorch backprop on pinned/promoted live profiles
            weights_frozen = bool(
                NN_DISABLE_ONLINE_BACKPROP
                or (NN_FREEZE_LIVE_WEIGHTS
                    and (profile_key in PINNED_PROFILES or PROMOTED_STREAK_BY_PROFILE.get(profile_key, 0) >= MIN_CONSECUTIVE_PROMOTED_GENS))
            )
            train_histories = None if weights_frozen else prior_histories

            confidence, result = bridge.calculate_pool_and_forecast(
                profile_key=profile_key,
                risk_dial_r=task.risk_dial_r,
                candidate_symbols=task.candidate_symbols,
                replication_factor=task.replication_factor,
                ohlcv_by_symbol=ohlcv_by_symbol if ohlcv_by_symbol else None,
                prior_histories=train_histories,
            )

            if exec_penalty > 0.0:
                confidence = max(0.0, round(confidence - exec_penalty, 4))

            oos_passes = (
                oos["episodes"] >= MIN_OOS_EPISODES
                and oos["avg_sharpe"] >= MIN_OOS_SHARPE
                and oos["win_rate"] >= MIN_OOS_WIN_RATE
                and oos["net_pnl"] > 0.0
            )
            step_promoted = bool(
                result["is_promoted_for_live"]
                and confidence >= CONFIDENCE_THRESHOLD
                and oos_passes
            )

            if step_promoted:
                streak = PROMOTED_STREAK_BY_PROFILE.get(profile_key, 0) + 1
            else:
                streak = 0
            PROMOTED_STREAK_BY_PROFILE[profile_key] = streak
            live_gate_open = streak >= MIN_CONSECUTIVE_PROMOTED_GENS

            forecasts = result.get("forecast", {}).get("asset_forecasts", [])
            top_edge_bps = max(
                (abs(float(f.get("expected_return_bps", 0.0))) for f in forecasts),
                default=0.0,
            )
            if DETERMINISTIC_H2_MODE:
                h2_state = evaluate_h2_regime(adx_switch=H2_ADX_SWITCH)
                confidence = max(0.0, round(float(h2_state["confidence"]) - exec_penalty, 4))
                top_edge_bps = float(h2_state["expected_edge_bps"])
                live_gate_open = True
                streak = MIN_CONSECUTIVE_PROMOTED_GENS
                for rep in result["replicas"]:
                    rep["candidate_symbols"] = h2_state["ranked_symbols"]
                print(
                    f"[H2-MONITOR] Profile={profile_key} | Signal={h2_state['signal']} | {h2_state['summary']}",
                    flush=True,
                )
            elif NN_USE_META_LABELER:
                meta_score = score_live_candidates(task.candidate_symbols, profile_key)
                if meta_score is not None:
                    confidence = max(0.0, round(float(meta_score["confidence"]) - exec_penalty, 4))
                    top_edge_bps = float(meta_score["expected_edge_bps"])
                    for rep in result["replicas"]:
                        rep["candidate_symbols"] = meta_score["ranked_symbols"]
                    print(
                        f"[META-LABELER] Profile={profile_key} | Best={meta_score['best_symbol']} | "
                        f"P(win)={confidence*100:.1f}% | Edge={top_edge_bps:.1f}bps | Regime={meta_score['regime']}",
                        flush=True,
                    )

            if task.command == TaskCommandType.RECALCULATE_POOL:
                cur.execute(
                    """
                    UPDATE strategy_pool sp
                    SET status = 'EXPIRED'
                    WHERE sp.profile_key = %s
                      AND sp.status = 'AVAILABLE'
                      AND EXISTS (
                          SELECT 1 FROM trading_history th WHERE th.pool_instance_id = sp.pool_instance_id
                      );
                    """,
                    (profile_key,),
                )
                cur.execute(
                    """
                    DELETE FROM strategy_pool sp
                    WHERE sp.profile_key = %s
                      AND sp.status = 'AVAILABLE'
                      AND NOT EXISTS (
                          SELECT 1 FROM trading_history th WHERE th.pool_instance_id = sp.pool_instance_id
                      );
                    """,
                    (profile_key,),
                )
                for rep in result["replicas"]:
                    enriched_payload = dict(rep["strategy_payload"])
                    enriched_payload.update({
                        "is_promoted_live": bool(live_gate_open and int(rep["replica_index"]) == 1),
                        "confidence_score": round(float(confidence), 4),
                        "expected_return_bps": round(float(top_edge_bps), 2),
                        "consecutive_promoted_gens": int(streak),
                        "oos_avg_sharpe": round(oos["avg_sharpe"], 4),
                        "oos_win_rate": round(oos["win_rate"], 4),
                    })
                    cur.execute(
                        """
                        INSERT INTO strategy_pool
                            (pool_instance_id, profile_key, replica_index, risk_dial_r, jitter_delta, strategy_payload, candidate_symbols, status)
                        VALUES (%s, %s, %s, %s, %s::jsonb, %s::jsonb, %s::jsonb, 'AVAILABLE');
                        """,
                        (
                            str(uuid4()),
                            profile_key,
                            rep["replica_index"],
                            task.risk_dial_r,
                            json.dumps(rep["jitter_delta"]),
                            json.dumps(enriched_payload),
                            json.dumps(rep["candidate_symbols"]),
                        ),
                    )

                model_id = str(uuid4())
                version_tag = f"{profile_key}_gen{result.get('generation', 1)}"
                meta_payload = {
                    "profile_key": profile_key,
                    "version_tag": version_tag,
                    "ohlcv_symbols": list(ohlcv_by_symbol.keys()),
                    "generation_count": bridge.generation_count,
                    "generation_by_profile": bridge.generation_by_profile,
                    "promoted_streak_by_profile": {profile_key: streak},
                    "confidence_ema_by_profile": getattr(bridge, "_confidence_ema_by_profile", {}),
                    "oos": oos,
                    "confidence": confidence,
                    "live_gate_open": live_gate_open,
                    "weights_frozen": weights_frozen,
                }
                raw_bundle = BrainStateCodec.dump_state_bundle(
                    bridge.model,
                    bridge.optimizer,
                    meta_payload,
                    confidence,
                )
                cur.execute(
                    """
                    INSERT INTO nn_model_checkpoints
                        (model_id, version_tag, architecture_config, weights_blob, optimizer_blob, scaler_blob, confidence_score, is_promoted_live, is_pinned)
                    VALUES (%s, %s, %s::jsonb, %s, %s, %s, %s, %s, FALSE);
                    """,
                    (
                        model_id,
                        version_tag,
                        json.dumps({
                            "hidden_dim": bridge.model.hidden_dim,
                            "profile_key": profile_key,
                            "model_arch": "PortfolioConditionedQuantNet_v2_isolated",
                        }),
                        raw_bundle,
                        b"",
                        b"{}",
                        confidence,
                        live_gate_open,
                    ),
                )
                cur.execute(
                    """
                    DELETE FROM nn_model_checkpoints
                    WHERE COALESCE(is_pinned, FALSE) = FALSE
                      AND model_id NOT IN (
                        (SELECT model_id FROM nn_model_checkpoints ORDER BY created_at DESC LIMIT %s)
                        UNION
                        (SELECT DISTINCT ON (regexp_replace(version_tag, '_gen[0-9]+$', '')) model_id
                         FROM nn_model_checkpoints
                         ORDER BY regexp_replace(version_tag, '_gen[0-9]+$', ''), created_at DESC)
                        UNION
                        (SELECT model_id FROM nn_model_checkpoints WHERE is_promoted_live = true ORDER BY created_at DESC LIMIT 5)
                    );
                    """,
                    (MAX_CHECKPOINTS_RETAINED,),
                )

                saved_log_msg = (
                    f"[NN-STATE-SAVED] Profile={profile_key} | Tag={version_tag} | "
                    f"ModelId={model_id[:8]} | Size={len(raw_bundle)/1024.0:.1f}KB | "
                    f"Conf={confidence*100:.1f}% | LiveGate={live_gate_open} | "
                    f"Frozen={weights_frozen} | Storage=PostgreSQL"
                )

                # Mirror promoted checkpoints to host disk automatically as golden snapshots
                if live_gate_open:
                    snap_path = export_checkpoint_snapshot_to_disk(version_tag, raw_bundle, meta_payload)
                    if snap_path:
                        snapshot_log_msg = f"[NN-STATE-SNAPSHOT] Golden promoted backup -> {snap_path} ({len(raw_bundle)/1024.0:.1f}KB)"
        conn.commit()

    print(
        f"[NN-EVOLUTION] Profile={profile_key} | Gen={result.get('generation', 0)} | "
        f"OHLCV={len(ohlcv_by_symbol)}/{len(task.candidate_symbols)} | "
        f"OOS(n={oos['episodes']} WR={oos['win_rate']*100:.0f}% Sh={oos['avg_sharpe']:.2f} PnL=${oos['net_pnl']:.2f}) | "
        f"Edge={top_edge_bps:.1f}bps | Streak={streak}/{MIN_CONSECUTIVE_PROMOTED_GENS} | "
        f"Winner=#{result['winning_prior_replica']} | Loss={result.get('train_loss', 0.0):.4f} | "
        f"Conf={confidence*100:.1f}% | LiveGate={live_gate_open}",
        flush=True,
    )
    if saved_log_msg:
        print(saved_log_msg, flush=True)
    if snapshot_log_msg:
        print(snapshot_log_msg, flush=True)

    return confidence, {
        "profile_key": profile_key,
        "winning_prior_replica": result["winning_prior_replica"],
        "is_promoted_for_live": live_gate_open,
        "replicas_generated": len(result["replicas"]),
    }


def main() -> None:
    try_restore_latest_checkpoint()

    rmq_host = os.getenv("RABBITMQ_HOST", "localhost")
    rmq_port = int(os.getenv("RABBITMQ_PORT", "5672"))
    params = pika.ConnectionParameters(host=rmq_host, port=rmq_port)
    connection = pika.BlockingConnection(params)
    channel = connection.channel()

    channel.queue_declare(queue=INPUT_QUEUE, durable=True)
    channel.queue_declare(
        queue=OUTPUT_QUEUE,
        durable=True,
        arguments={"x-max-length": 1, "x-overflow": "drop-head"},
    )
    channel.basic_qos(prefetch_count=1)

    def _on_message(ch, method, properties, body):
        try:
            process_single_task(ch, body, handle_task)
        finally:
            ch.basic_ack(delivery_tag=method.delivery_tag)

    channel.basic_consume(queue=INPUT_QUEUE, on_message_callback=_on_message)
    print(
        f"[quant_nn_worker] Ready (isolated per-profile brains, freeze_live={NN_FREEZE_LIVE_WEIGHTS}, backup_dir={NN_CHECKPOINT_BACKUP_DIR}). Listening...",
        flush=True,
    )
    channel.start_consuming()


if __name__ == "__main__":
    main()
