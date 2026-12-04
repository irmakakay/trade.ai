#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="/Users/irmcdaddy/workspace/trade.ai/quant-core"
cd "$REPO_ROOT"

GREEN='\033[0;32m'
CYAN='\033[0;36m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'

ok()   { echo -e "${GREEN}[OK]${NC} $1"; }
warn() { echo -e "${YELLOW}[WARN]${NC} $1"; }
fail() { echo -e "${RED}[FAIL]${NC} $1" >&2; exit 1; }

echo -e "${CYAN}━━━ [$(date +%H:%M:%S)] Pre-Flight Checks & Live Arming (Revolut X Spot) ━━━${NC}"

[[ -f "$REPO_ROOT/.env" ]] || fail "Missing $REPO_ROOT/.env"

# 1. Validate credentials & safely flip REVX_DRY_RUN=false (preserves multiline PEM keys)
python3 - << 'PYEOF'
import sys
from pathlib import Path

env_path = Path("/Users/irmcdaddy/workspace/trade.ai/quant-core/.env")
raw = env_path.read_text(encoding="utf-8")
lines = raw.splitlines()

has_key = any(ln.strip().startswith("REVX_API_KEY=") and len(ln.split("=", 1)[1].strip()) > 5 for ln in lines)
has_pem = any(ln.strip().startswith("REVX_PRIVATE_KEY_PEM=") and len(ln.split("=", 1)[1].strip()) > 10 for ln in lines)

if not has_key or not has_pem:
    sys.exit("[FAIL] REVX_API_KEY or REVX_PRIVATE_KEY_PEM is missing/empty in .env — aborting live arm.")

out = []
found_dry = False
for ln in lines:
    if ln.strip().startswith("REVX_DRY_RUN="):
        out.append("REVX_DRY_RUN=false")
        found_dry = True
    else:
        out.append(ln)

if not found_dry:
    out.append("REVX_DRY_RUN=false")

env_path.write_text("\n".join(out) + "\n", encoding="utf-8")
print("[OK] Verified REVX_API_KEY + REVX_PRIVATE_KEY_PEM and set REVX_DRY_RUN=false in .env")
PYEOF

# 2. Verify quant-api readiness before arming live execution
API_CODE=$(curl -s --max-time 3 -o /dev/null -w "%{http_code}" http://localhost:8080/health/ready || echo "000")
if [[ "$API_CODE" != "200" ]]; then
  warn "quant-api not ready (HTTP $API_CODE); starting core services..."
  docker compose up -d postgres rabbitmq nn-worker quant-api
  for i in {1..25}; do
    API_CODE=$(curl -s --max-time 2 -o /dev/null -w "%{http_code}" http://localhost:8080/health/ready || echo "000")
    [[ "$API_CODE" == "200" ]] && break
    sleep 1
  done
  [[ "$API_CODE" == "200" ]] || fail "quant-api failed readiness check"
fi
ok "quant-api is READY (HTTP 200)"

# 3. Force-recreate single concentrated agent container with REVX_DRY_RUN=false
docker compose --profile agents up -d --force-recreate --scale quant-agents=1 quant-agents
sleep 5

# 4. Verify live runtime flags inside container
echo -e "\n${CYAN}━━━ Live Container Verification ━━━${NC}"
docker exec quant-core-quant-agents-1 sh -c '
  echo "GATEWAY=$EXECUTION_GATEWAY | AUTH=$REVX_AUTH_PROVIDER | DRY_RUN=$REVX_DRY_RUN"
  echo "PROFILE=$AGENT_PROFILE_KEY | SWING_H2=$ENABLE_SWING_MODE | ADX_SWITCH=$H2_ADX_SWITCH | MAX_CONCURRENT=$REVX_MAX_CONCURRENT_POSITIONS"
  echo "TARGET_USDT=$REVX_TARGET_ORDER_USDT | MAX_ORDER=$REVX_MAX_ORDER_USDT | VOL_TARGET=$H2_ENABLE_VOL_TARGETING"
  if [ "$REVX_DRY_RUN" != "false" ]; then
    echo "[FAIL] Container did not pick up REVX_DRY_RUN=false!" >&2
    exit 1
  fi
'
ok "Live Revolut X execution is ARMED (REVX_DRY_RUN=false, single \$45 slot)"

echo -e "\n${CYAN}━━━ Fee Telemetry & Recent Agent Logs ━━━${NC}"
curl -s http://localhost:8080/api/v1/telemetry/fees && echo
docker compose --profile agents logs --tail=15 quant-agents