# Copilot context

Start at [copilot-instructions.md](copilot-instructions.md). It routes to one skill under `skills/`.

- `skills/review-change/` — review a diff or plan; do not implement.
- `skills/implement-api/`, `implement-agents/`, `implement-python-nn/`, `implement-postgres/`, `implement-react-ui/` — write code in that surface only.
- `skills/guard-architecture/`, `guard-contracts/`, `abstract-integrations/` — load only when a boundary, wire shape, or external provider changes.
- `skills/verify-tests/` — pick the smallest proving command.
- `instructions/` — path triggers that point at those skills. They do not add rules.

Workflows: `ci-dotnet.yml`, `ci-python-nn.yml`, `ci-react-ui.yml`, `ci-infra-smoke.yml`.

