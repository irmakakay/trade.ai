---
name: abstract-integrations
description: Use when adding or moving an external API, market-data source, broker, or other outside system. Do not use for internal Postgres or RabbitMQ call sites that already have one owner.
---

# External integration dispatch

Router: [copilot-instructions.md](../../copilot-instructions.md)

Callers depend on a port. A composition root reads config and env vars once, then supplies the matching strategy. Call sites do not branch on vendor names, URLs, or SDK types.

## Shape
- One interface per capability, not one god client. Split live reads, historical reads, and order submission.
- A mediator or factory selects the strategy at startup. An unknown provider name fails startup. It does not silently fall through to Binance or Revolut.
- Vendor URLs, auth, parsing, and retries stay inside that strategy.
- The default selection must preserve current behavior. Adding the abstraction is not a feed or venue cutover.
- Do not wrap Postgres or RabbitMQ in a swappable strategy unless a second implementation is actually required.

## Copy these seams
- `EXECUTION_GATEWAY` selects `IOrderExecutionGateway` in `ExecutionServiceCollectionExtensions`.
- `REVX_AUTH_PROVIDER` selects the authenticator. Secrets stay on that strategy.
- `EPISODE_SETTLEMENT_MODE` selects `IPositionSettlementStrategy`.

## Current gaps — do not add another direct client beside these
- Live ticks: `BinanceMarketFeedHostedService` owns the Binance WebSocket and the synthetic fallback.
- H2 bars: `SwingRegimeEngine` fetches Binance klines directly.
- NN history: `quant_nn_engine/data/binance_vision.py` fetches public archives directly.

When the task is the provider split, move each of those behind the port and select it with `MARKET_DATA_LIVE_PROVIDER` and `MARKET_DATA_HISTORICAL_PROVIDER`. Keep Binance as the default. Document the dispatch with one component diagram and one startup sequence diagram in the repo README for that surface.

## Load next
- Which service may own the client: [guard-architecture](../guard-architecture/SKILL.md)
- Api feed host: [implement-api](../implement-api/SKILL.md)
- Venue or H2 data call: [implement-agents](../implement-agents/SKILL.md)
- Python archive reader: [implement-python-nn](../implement-python-nn/SKILL.md)
