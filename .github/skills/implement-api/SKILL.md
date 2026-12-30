---
name: implement-api
description: Use when editing src/QuantCore.Api or its hosted services, repositories, queue publisher, or dashboard stream. Do not use for agent execution, H2 strategy, or Python NN code.
---

# Implement QuantCore.Api

Router: [copilot-instructions.md](../../copilot-instructions.md)

## Rules
- Target `net9.0`. Do not retarget or restyle unrelated files.
- DTOs stay in `QuantCore.Contracts` as sealed records or readonly record structs.
- Pass `CancellationToken` into Npgsql, Dapper, and RabbitMQ calls.
- Serve `quant-ui` from Kestrel. Do not add a UI container.
- New market-data code goes behind a reader selected at startup. Load [abstract-integrations](../abstract-integrations/SKILL.md) before adding or moving a feed client.
- Repository and queue behavior is proven with Testcontainers, not mocks.

## Load next
- New or changed SQL: [implement-postgres](../implement-postgres/SKILL.md)
- Message or endpoint contract: [guard-contracts](../guard-contracts/SKILL.md)
- Compose, queues, or feed ownership: [guard-architecture](../guard-architecture/SKILL.md)
- Tests to run: [verify-tests](../verify-tests/SKILL.md)
