#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$REPO_ROOT"

PG_USER="${POSTGRES_USER:-quant}"
PG_DB="${POSTGRES_DB:-quantcore}"
CMD="${1:-list}"
TAG="${2:-}"

dc() { docker compose --project-directory "$REPO_ROOT" -f "$REPO_ROOT/docker-compose.yml" "$@"; }

case "$CMD" in
  list)
    dc exec -T postgres psql -U "$PG_USER" -d "$PG_DB" -c "
      SELECT version_tag,
             ROUND(confidence_score * 100, 1) AS conf_pct,
             is_promoted_live AS promoted,
             COALESCE(is_pinned, FALSE) AS pinned,
             ROUND(octet_length(weights_blob) / 1024.0, 1) AS size_kb,
             created_at
      FROM nn_model_checkpoints
      ORDER BY COALESCE(is_pinned, FALSE) DESC, created_at DESC
      LIMIT 20;
    "
    ;;
  pin)
    [[ -n "$TAG" ]] || { echo "Usage: $0 pin <version_tag>"; exit 1; }
    dc exec -T postgres psql -v ON_ERROR_STOP=1 -U "$PG_USER" -d "$PG_DB" -c "
      UPDATE nn_model_checkpoints SET is_pinned = TRUE WHERE version_tag = '$TAG';
    "
    mkdir -p "$REPO_ROOT/backups/nn_checkpoints"
    dc exec -T postgres psql -t -A -U "$PG_USER" -d "$PG_DB" -c "
      SELECT encode(weights_blob, 'base64') FROM nn_model_checkpoints WHERE version_tag = '$TAG' ORDER BY created_at DESC LIMIT 1;
    " | tr -d '\n\r ' | base64 -d > "$REPO_ROOT/backups/nn_checkpoints/${TAG}.pinned.bin"
    echo "[OK] Pinned '$TAG' in PostgreSQL and exported to backups/nn_checkpoints/${TAG}.pinned.bin"
    ;;
  unpin)
    [[ -n "$TAG" ]] || { echo "Usage: $0 unpin <version_tag>"; exit 1; }
    dc exec -T postgres psql -v ON_ERROR_STOP=1 -U "$PG_USER" -d "$PG_DB" -c "
      UPDATE nn_model_checkpoints SET is_pinned = FALSE WHERE version_tag = '$TAG';
    "
    echo "[OK] Unpinned '$TAG'"
    ;;
  restore)
    [[ -n "$TAG" ]] || { echo "Usage: $0 restore <version_tag>"; exit 1; }
    dc exec -T postgres psql -v ON_ERROR_STOP=1 -U "$PG_USER" -d "$PG_DB" -c "
      UPDATE nn_model_checkpoints SET is_pinned = TRUE, created_at = NOW() WHERE version_tag = '$TAG';
    "
    dc up -d --no-deps --force-recreate nn-worker
    sleep 4
    dc logs --tail=10 nn-worker
    ;;
  *)
    echo "Usage: $0 {list|pin <tag>|unpin <tag>|restore <tag>}"
    exit 1
    ;;
esac
