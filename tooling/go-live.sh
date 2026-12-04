#!/usr/bin/env bash
set -euo pipefail
REPO_ROOT="/Users/irmcdaddy/workspace/trade.ai/quant-core"
cd "$REPO_ROOT"

if [[ ! -f "$REPO_ROOT/.env" ]] || ! grep -q '^REVX_API_KEY=.\+' "$REPO_ROOT/.env"; then
  echo "[FAIL] Missing REVX_API_KEY in .env — cannot arm live Revolut X execution." >&2
  exit 1
fi

python3 - << 'PYEOF'
from pathlib import Path
p = Path("/Users/irmcdaddy/workspace/trade.ai/quant-core/.env")
lines = p.read_text(encoding="utf-8").splitlines()
out, found = [], False
for ln in lines:
    if ln.strip().startswith("REVX_DRY_RUN="):
        out.append("REVX_DRY_RUN=false")
        found = True
    else:
        out.append(ln)
if not found:
    out.append("REVX_DRY_RUN=false")
p.write_text("\n".join(out) + "\n", encoding="utf-8")
PYEOF

docker compose --profile agents up -d --force-recreate --scale quant-agents=1 quant-agents
sleep 4
docker exec quant-core-quant-agents-1 sh -c 'echo "[ARMED LIVE] GATEWAY=$EXECUTION_GATEWAY | AUTH=$REVX_AUTH_PROVIDER | DRY_RUN=$REVX_DRY_RUN | TARGET=$REVX_TARGET_ORDER_USDT | MAX_CONCURRENT=$REVX_MAX_CONCURRENT_POSITIONS | VOL_TARGET=$H2_ENABLE_VOL_TARGETING"'
