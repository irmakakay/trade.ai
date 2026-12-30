---
name: review-change
description: Use when reviewing a diff, PR, or plan without implementing it. Do not use as the primary skill for writing code.
---

# Review a change

Router: [copilot-instructions.md](../../copilot-instructions.md)

## Procedure
1. List touched paths. Load only the matching implement or guard skill.
2. Check behavior, not style. Prefer a miss over a speculative comment.
3. Lead with findings ordered by severity. Cite the file and the broken behavior.
4. Do not edit during a review unless the user asks for the fix.

## Always check when the path is touched
- Live arming: no `REVX_DRY_RUN=false`, no `tooling/runner.sh`, no agent recreate.
- Entry and exit: new gates cover both fresh entries and carry-over buys, and never block exits.
- Queue law, brain purity, contract parity, and lock SQL match the linked skill.
- A new external client is behind a config-selected strategy. Vendor names do not leak into callers. See [abstract-integrations](../abstract-integrations/SKILL.md).
- Tests named in [verify-tests](../verify-tests/SKILL.md) were run, or the gap is stated.

## Load next
- Boundaries: [guard-architecture](../guard-architecture/SKILL.md)
- Wire shape: [guard-contracts](../guard-contracts/SKILL.md)
- Agents or H2: [implement-agents](../implement-agents/SKILL.md)
