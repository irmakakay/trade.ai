---
name: guard-architecture
description: Use when changing service boundaries, Docker Compose, RabbitMQ queues, market-data clients, or deciding which project may touch Postgres, Binance, or broker secrets. Do not use for ordinary endpoint, strategy, or UI edits.
---

# Architecture boundaries

Router: [copilot-instructions.md](../../copilot-instructions.md)

## Owners
- `QuantCore.Api` owns external market streams, pool checkout, slice locks, and queue publication.
- `quant_nn_worker/adapter/` owns RabbitMQ consumption and checkpoint persistence.
- `quant_nn_worker/brain/` is pure `torch`/`numpy`. No DB, AMQP, HTTP, or broker imports.
- `QuantCore.Agents` owns H2 decisions and order routing. It must not gain a new exchange or a new database.

## Current exceptions — do not expand
- Agents already use `POSTGRES_CONNECTION` for `h2_position_state` and `live_venue_positions`.
- `SwingRegimeEngine` already fetches Binance klines directly.
- New or second external clients follow [abstract-integrations](../abstract-integrations/SKILL.md). Do not add another direct vendor call while leaving the old one in place.

## Queue law
- `input_queue`: FIFO, `prefetch_count=1`.
- `output_queue`: `x-max-length: 1`, `x-overflow: drop-head`.
- If `message_count == 0` after a terminal transition, republish the terminal status.

## Load next
- Queue or lock SQL: [implement-postgres](../implement-postgres/SKILL.md)
- C#/Python message shape: [guard-contracts](../guard-contracts/SKILL.md)
- External API or provider selection: [abstract-integrations](../abstract-integrations/SKILL.md)
- Feed hosted service: [implement-api](../implement-api/SKILL.md)
- Before merge: [review-change](../review-change/SKILL.md)
