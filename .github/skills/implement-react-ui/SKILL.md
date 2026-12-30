---
name: implement-react-ui
description: Use when editing src/quant-ui. Do not use for API endpoints, agent logic, or Python code.
---

# React realtime UI

Router: [copilot-instructions.md](../../copilot-instructions.md)

## Rules
- Do not store high-frequency ticks in React state.
- Write `MARKET_TICK` and agent frames through refs into Lightweight Charts (`seriesRef.current.update()`).
- UI talks only to the Api WebSocket and HTTP surface. No direct Binance, Postgres, or RabbitMQ access.
- Keep the production bundle buildable with the existing Vite script.

## Load next
- Frame or payload shape: [guard-contracts](../guard-contracts/SKILL.md)
- Stream publisher: [implement-api](../implement-api/SKILL.md)
- Build check: [verify-tests](../verify-tests/SKILL.md)
