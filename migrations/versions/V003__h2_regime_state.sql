CREATE TABLE IF NOT EXISTS h2_position_state (
    symbol TEXT PRIMARY KEY,
    sleeve TEXT NOT NULL,
    entry_price NUMERIC(24,10) NOT NULL,
    quantity NUMERIC(24,10) NOT NULL,
    stop_price NUMERIC(24,10) NOT NULL,
    tp_price NUMERIC(24,10),
    best_price NUMERIC(24,10) NOT NULL,
    entry_fee_usdt NUMERIC(18,8) NOT NULL DEFAULT 0,
    entry_bar_open_ms BIGINT NOT NULL DEFAULT 0,
    opened_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS h2_symbol_cooldowns (
    symbol TEXT PRIMARY KEY,
    cooldown_until TIMESTAMPTZ NOT NULL,
    last_entry_bar_ms BIGINT NOT NULL DEFAULT 0,
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
