#!/usr/bin/env bash
# =============================================================================
# script0_devops.sh — the ONLY script you run on the host.
#
# Starts the convoy-devops OPERATOR node, which then runs the entire PoC
# (script1 … script8) from inside itself via DEVOPS/poc1/orchestrate_poc1.sh.
# Everything after this happens inside convoy-devops.
#
# From a fresh clone you need only Docker + this script: it builds the two
# host-side images (convoy-cairo-builder, convoy-prover-api) if they're missing.
#
# Usage:
#   bash SIMULATOR/poc1/demo/scripts/script0_devops.sh
# =============================================================================
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../../../.." && pwd)"
cd "${REPO_ROOT}"
# devops talks to the HOST engine via docker.sock, so every repo path the inner
# scripts hand the engine must be a HOST path. On Docker Desktop the engine (a
# Linux VM) sees the Windows drives at /run/desktop/mnt/host/<drive> — colon-free,
# so it's valid as this container's mount target too. Translate the Git Bash
# /c/... form to it; on a native-Linux engine, pass through unchanged.
#
# CRITICAL: do NOT export this. Git Bash/MSYS mangles an *exported* POSIX path it
# doesn't recognise (/run/...) into "C:/Program Files/Git/run/..." when the native
# docker-compose.exe reads it. Writing it to a .env FILE makes compose substitute
# the value verbatim — the shell→exe conversion never happens.
case "${REPO_ROOT}" in
  /[a-z]/*) HOST_REPO_ROOT="/run/desktop/mnt/host${REPO_ROOT}" ;;  # /c/Users/... → /run/desktop/mnt/host/c/Users/...
  *)        HOST_REPO_ROOT="${REPO_ROOT}" ;;
esac
printf 'HOST_REPO_ROOT=%s\n' "${HOST_REPO_ROOT}" > DEVOPS/poc1/.env
printf 'CONVOY_SCENARIO=%s\n' "${CONVOY_SCENARIO:-area-safe}" >> DEVOPS/poc1/.env
printf 'CONVOY_METRICS_DIR=%s\n' "${CONVOY_METRICS_DIR:-}" >> DEVOPS/poc1/.env
printf 'CONVOY_GAME_MODE=%s\n' "${CONVOY_GAME_MODE:-0}" >> DEVOPS/poc1/.env

# The pipeline (run inside convoy-devops) launches sibling containers from two
# images that the host side does not build via compose. Build each if it's
# missing, so a fresh clone needs only Docker + this script. (convoy-prover-api
# is also declared with build: in the L2 compose, but we build it up front so a
# build error surfaces HERE, before the stack starts, not mid-pipeline.)
build_if_missing() {
  # $1 = image tag, $2 = human name; remaining args = `docker build` args
  tag="$1"; name="$2"; shift 2
  if docker image inspect "${tag}" >/dev/null 2>&1; then
    echo "[devops] image ${name} already present — skipping build"
  else
    echo "[devops] building ${name} (first run only; this can take a while)…"
    docker build -t "${tag}" "$@"
  fi
}
build_if_missing convoy-cairo-builder:latest convoy-cairo-builder LAYER2/vendor/cairo-builder/
build_if_missing convoy-prover-api:latest    convoy-prover-api    -f PROOF/poc1/prover-api/Dockerfile .

echo "[devops] building + starting convoy-devops  (HOST_REPO_ROOT=${HOST_REPO_ROOT})"
echo "[devops] first build downloads the static Docker CLI (~70 MB); later runs use the cache."
docker compose --env-file DEVOPS/poc1/.env --project-directory . -f DEVOPS/poc1/docker-compose.devops.yml up -d --build --remove-orphans

echo "[devops] following the run — Ctrl+C only stops watching; the run keeps going inside the container:"
echo
docker logs -f convoy-devops
