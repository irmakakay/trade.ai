---
name: implement-python-nn
description: Use when editing quant_nn_worker or quant_nn_engine. Do not use for C# API, agent execution, or React UI.
---

# Implement Python NN

Router: [copilot-instructions.md](../../copilot-instructions.md)

## Rules
- `brain/` imports only `torch` and `numpy` (plus pure local math). No DB, AMQP, HTTP, or broker imports.
- `adapter/` validates with Pydantic v2 before calling the brain.
- Stream histories with generators. Do not materialize multi-year lists.
- Write checkpoints through `io.BytesIO` to Postgres `BYTEA`.
- Historical archive reads stay behind one reader in `quant_nn_engine/data/`. Load [abstract-integrations](../abstract-integrations/SKILL.md) before adding another source.
- Keep the 8 GB M1 constraint: no new GPU-only dependency on the default path.

## Load next
- Queue payload or schema field: [guard-contracts](../guard-contracts/SKILL.md)
- Checkpoint or pool SQL: [implement-postgres](../implement-postgres/SKILL.md)
- Adapter/brain import boundary: [guard-architecture](../guard-architecture/SKILL.md)
- Tests to run: [verify-tests](../verify-tests/SKILL.md)
