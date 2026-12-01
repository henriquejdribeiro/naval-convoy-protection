#!/usr/bin/env bash
# =============================================================================
# script0_devops.sh (PoC2) — the ONLY script you run on the host for PoC2.
# Boots convoy-devops, which runs DEVOPS/poc2/orchestrate_poc2.sh inside itself.
#   bash SIMULATOR/poc2/demo/scripts/script0_devops.sh
# =============================================================================
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../../../.." && pwd)"
cd "${REPO_ROOT}"
case "${REPO_ROOT}" in
  /[a-z]/*) HOST_REPO_ROOT="/run/desktop/mnt/host${REPO_ROOT}" ;;
  *)        HOST_REPO_ROOT="${REPO_ROOT}" ;;
esac
# HOST_REPO_ROOT + the poc2 orchestrator selector → compose substitutes both verbatim.
printf 'HOST_REPO_ROOT=%s\nORCHESTRATE_SCRIPT=%s\n' "${HOST_REPO_ROOT}" "DEVOPS/poc2/orchestrate_poc2.sh" > DEVOPS/.env

docker image inspect convoy-cairo-builder:latest >/dev/null 2>&1 \
  || { echo "[devops] sibling image convoy-cairo-builder:latest is missing — build it first" >&2; exit 1; }

echo "[devops] building + starting convoy-devops  (HOST_REPO_ROOT=${HOST_REPO_ROOT})"
docker compose --env-file DEVOPS/.env --project-directory . -f DEVOPS/docker-compose.devops.yml up -d --build --remove-orphans

echo "[devops] following the run — Ctrl+C only stops watching; the run keeps going inside the container:"
echo
docker logs -f convoy-devops