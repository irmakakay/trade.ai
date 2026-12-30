---
name: implement-postgres
description: Use when editing migrations or SQL that checks out a pool slot, locks a symbol, or stores positions, checkpoints, or execution history. Do not use for non-SQL refactors.
---

# Postgres concurrency

Router: [copilot-instructions.md](../../copilot-instructions.md)

## Rules
- Quantities and USDT balances use `NUMERIC(28, 10)` unless an existing table already uses a narrower numeric. Match the table you are altering.
- Pool checkout uses `FOR UPDATE SKIP LOCKED` ordered by `replica_index ASC`.
- Symbol locks must succeed only when `locked_by_agent IS NULL OR lock_expires_at < NOW()`, reserve the slice, and clear or set the lock in the same transaction.
- Migrations are forward-only, idempotent, and numbered. Runner must succeed twice.
- Do not mock Postgres to claim a lock or checkout is correct.

## Load next
- Which service may own the table: [guard-architecture](../guard-architecture/SKILL.md)
- Api repository change: [implement-api](../implement-api/SKILL.md)
- Agent ledger change: [implement-agents](../implement-agents/SKILL.md)
- Proof: [verify-tests](../verify-tests/SKILL.md)
