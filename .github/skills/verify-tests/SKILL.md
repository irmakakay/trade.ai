---
name: verify-tests
description: Use after a code change, or during review, to choose the smallest test command. Do not use to decide product behavior.
---

# Verify the change

Router: [copilot-instructions.md](../../copilot-instructions.md)

Run only the suite that covers the edit.

| Surface | Command |
| :--- | :--- |
| Contracts or gateway unit behavior | `dotnet test tests/QuantCore.Tests/QuantCore.Tests.csproj --configuration Release /p:CollectCoverage=true "/p:Include=[QuantCore.Contracts]*" /p:Threshold=80 /p:ThresholdType=line` |
| Agents | `dotnet test tests/QuantCore.Agents.Tests/QuantCore.Agents.Tests.csproj --configuration Release` |
| Api repositories or queues | `dotnet test tests/QuantCore.IntegrationTests/QuantCore.IntegrationTests.csproj --configuration Release` (Docker required) |
| Python worker | `pytest tests/quant_nn_worker_tests --cov=src/quant_nn_worker --cov-fail-under=65` |
| Python engine | `pytest tests/quant_nn_engine_tests --cov=src/quant_nn_engine --cov-fail-under=65` |
| React | `npm run build` in `src/quant-ui` |

## Rules
- Coverage gates: Contracts line coverage >= 80%. Python >= 65%. Api and Agents coverage is reported, not gated.
- Do not mock Npgsql or RabbitMQ to raise coverage.
- Exclude only `Program.cs` wiring from Api coverage.
- CI still installs .NET `8.0.x` while projects target `net9.0`. Do not change either unless the task is the toolchain.

## Load next
- A failure that crosses a boundary: [review-change](../review-change/SKILL.md)
