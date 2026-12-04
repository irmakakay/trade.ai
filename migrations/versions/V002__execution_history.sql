CREATE TABLE IF NOT EXISTS execution_history (
    id BIGSERIAL PRIMARY KEY,
    client_order_id UUID NOT NULL,
    provider TEXT NOT NULL,
    execution_mode TEXT NOT NULL,
    symbol TEXT NOT NULL,
    side TEXT NOT NULL,
    requested_qty NUMERIC(24,10) NOT NULL,
    reference_price NUMERIC(24,10) NOT NULL,
    executed_price NUMERIC(24,10) NOT NULL,
    slippage_bps NUMERIC(18,6) NOT NULL DEFAULT 0,
    fee_usdt NUMERIC(18,8) NOT NULL DEFAULT 0,
    accepted BOOLEAN NOT NULL,
    venue_order_id TEXT,
    raw_message TEXT,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_execution_history_created_at ON execution_history (created_at DESC);

CREATE TABLE IF NOT EXISTS live_venue_positions (
    symbol TEXT PRIMARY KEY,
    provider TEXT NOT NULL,
    open_qty NUMERIC(24,10) NOT NULL,
    avg_entry_price NUMERIC(24,10) NOT NULL,
    last_order_id UUID,
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

ALTER TABLE nn_model_checkpoints
    ADD COLUMN IF NOT EXISTS is_pinned BOOLEAN NOT NULL DEFAULT FALSE;
