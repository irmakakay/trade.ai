---
name: guard-contracts
description: Use when a C# contract, Python Pydantic schema, WebSocket frame, or public API payload changes. Do not use for internal refactors that preserve the wire shape.
---

# Cross-language contracts

Router: [copilot-instructions.md](../../copilot-instructions.md)

## Rules
- `src/QuantCore.Contracts/Messaging/QueueContracts.cs` and `src/quant_nn_worker/adapter/schemas.py` change in the same edit.
- Episode and domain contracts follow the same parity rule when their Python mirror exists.
- Add or update `tests/QuantCore.Tests/ContractParityTests.cs` for every changed field.
- Do not invent a second DTO for the same wire message.
- Breaking a live frame or queue field requires an explicit compatibility note in the change summary.

## Load next
- Publisher side: [implement-api](../implement-api/SKILL.md)
- Consumer side: [implement-python-nn](../implement-python-nn/SKILL.md)
- Proof: [verify-tests](../verify-tests/SKILL.md)
