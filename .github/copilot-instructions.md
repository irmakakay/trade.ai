# QuantCore Copilot entry

This file is the only always-loaded router. Read it before editing or reviewing. Then load **one** skill. Load a second skill only when its description matches the task. Do not open every skill or every file under `skills/references/`.

Other agents start at [AGENTS.md](../AGENTS.md), which points here.

## Procedure
1. Classify the task: `implement` or `review`.
2. Pick the primary skill from the table.
3. Follow that skill's `Load next` links only when the named trigger happens.
4. For implementation, finish with [verify-tests](skills/verify-tests/SKILL.md).
5. For review, start with [review-change](skills/review-change/SKILL.md), then the skill for each touched path. Do not edit unless asked.

## Always on
- No paid market-data APIs, cloud SDKs, or subscription feeds.
- `quant_nn_worker/brain/` has no database, AMQP, HTTP, or broker imports.
- Queue and domain contracts in C# and Python change together.
- Do not set `REVX_DRY_RUN=false`, run `tooling/runner.sh`, or recreate agents unless the user explicitly asks to arm live trading.
- Projects target `net9.0`. CI still installs .NET `8.0.x`. Do not change either unless the task is the toolchain.
- Output the decision and the diff. Skip greetings and unchanged code. If a blocking fact is missing, ask one question and stop.

## Route

| Task | Primary skill |
| :--- | :--- |
| Review a diff, PR, or plan | [review-change](skills/review-change/SKILL.md) |
| `src/QuantCore.Api/**` | [implement-api](skills/implement-api/SKILL.md) |
| `src/QuantCore.Agents/**` | [implement-agents](skills/implement-agents/SKILL.md) |
| `src/quant_nn_worker/**`, `src/quant_nn_engine/**` | [implement-python-nn](skills/implement-python-nn/SKILL.md) |
| `migrations/**` or lock/pool/ledger SQL | [implement-postgres](skills/implement-postgres/SKILL.md) |
| `src/quant-ui/**` | [implement-react-ui](skills/implement-react-ui/SKILL.md) |
| Wire DTO, schema, or WebSocket payload | [guard-contracts](skills/guard-contracts/SKILL.md) |
| Compose, queues, feed ownership, secrets | [guard-architecture](skills/guard-architecture/SKILL.md) |
| External API, venue, or market-data provider | [abstract-integrations](skills/abstract-integrations/SKILL.md) |
| Choose or run tests | [verify-tests](skills/verify-tests/SKILL.md) |

Path-scoped copies of this route live in `.github/instructions/`. They point at the same skills and do not add rules.
