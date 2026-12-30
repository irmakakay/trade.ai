---
name: implement-agents
description: Use when editing QuantCore.Agents, H2 regime logic, settlement, or execution gateways. Do not use for Api feed ingestion or Python model code.
---

# Implement QuantCore.Agents

Router: [copilot-instructions.md](../../copilot-instructions.md)

## Rules
- Keep `SwingRegimeEngine` deterministic. Do not put HTTP context enrichment or LLM calls inside it.
- Context, if added later, is consulted before entry claim and must never block an exit or protective stop.
- Live quantity is recalculated in `PromotedRoutingExecutionGateway`. A strategy-level quantity change does not by itself change the live order.
- Carry-over incremental buys are a second entry path. A new entry gate must cover both paths.
- Sells must still reach the live gateway when a reserved position exists.
- Do not flip `REVX_DRY_RUN`, run `tooling/runner.sh`, or recreate the agent container unless the user explicitly asks to arm live trading.
- A new venue, auth scheme, or market-data client uses the existing gateway dispatch. Load [abstract-integrations](../abstract-integrations/SKILL.md) first.

## Load next
- Position or ledger SQL: [implement-postgres](../implement-postgres/SKILL.md)
- Order DTO or API payload: [guard-contracts](../guard-contracts/SKILL.md)
- Boundary question: [guard-architecture](../guard-architecture/SKILL.md)
- Tests to run: [verify-tests](../verify-tests/SKILL.md)
