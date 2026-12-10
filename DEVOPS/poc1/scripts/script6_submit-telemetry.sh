#!/usr/bin/env bash
# =============================================================================
# script6_submit-telemetry.sh — tell ONE drone to submit its own telemetry.
#
# Usage:
#   ./DEVOPS/poc1/scripts/script6_submit-telemetry.sh <swarm> <drone_id> <cells.json>
#
# This script is now a THIN ORCHESTRATOR. It only:
#   1. resolves the mission context (which mission, which convoy_protocol
#      address, which L2 RPC) for <swarm>/<drone_id>, and
#   2. hands that context (env) + the cells JSON (stdin) to the drone's OWN
#      machine container, which runs LAYER2/poc1/node/submit_telemetry.sh to
#      serialise + sign + submit entirely by itself.
#
# The drone owns the action; the key never leaves convoy-machine-<swarm>-<id>.
# (Serialisation used to run in a sibling convoy-cairo-builder — that detour
# is gone; the machine image already has python3 + cairo-lang + starkli.)
#
# cells.json format (produced by script5_generate-mission.py, or hand-authored):
#   { "cells_x":[…], "cells_y":[…], "cells_p_contact":[…], "cells_ts":[…],
#     "path":[{"lon_e7":…,"lat_e7":…,"ts":…}, …] }
# =============================================================================

set -euo pipefail

REPO_ROOT="${HOST_REPO_ROOT:-$(cd "$(dirname "$0")/../../.." && pwd)}"
RPC_VERSION="0.8.1"
KEYSTORE_PWD="convoy"

# ── Arg parsing ─────────────────────────────────────────────────────────────
if [ $# -lt 3 ]; then
    echo "usage: $0 <swarm> <drone_id> <cells.json>" >&2
    exit 2
fi
SWARM="$1"
DRONE_ID="$2"
CELLS_JSON="$3"

case "${SWARM}" in alpha|bravo) ;; *) echo "swarm must be alpha|bravo"; exit 2;; esac
if ! [[ "${DRONE_ID}" =~ ^[1-5]$ ]]; then
    echo "drone_id must be 1..5" >&2; exit 2
fi
[ -f "${CELLS_JSON}" ] || { echo "missing cells file: ${CELLS_JSON}"; exit 2; }

MISSION_ID=$( [ "${SWARM}" = "alpha" ] && echo 1 || echo 2 )
MADARA_HOST="convoy-madara-${SWARM}"
RPC_VAR="MADARA_RPC_${SWARM^^}"
RPC_URL=${!RPC_VAR:-http://${MADARA_HOST}:9944/rpc/v${RPC_VERSION}}
CONV_ENV="${REPO_ROOT}/SIMULATOR/poc1/demo/.tmp-l2/convoy_l2_${SWARM}.env"

MACHINE="convoy-machine-${SWARM}-${DRONE_ID}"
docker ps --format '{{.Names}}' | grep -qx "${MACHINE}" \
    || { echo "drone machine ${MACHINE} not running — run up.sh + generate-drone-accounts first"; exit 1; }
[ -f "${CONV_ENV}" ]                || { echo "missing ${CONV_ENV}"; exit 1; }

UP="${SWARM^^}"
CONV_ADDR=$(grep "^CONVOY_PROTOCOL_ADDR_${UP}=" "${CONV_ENV}" | cut -d= -f2)
[ -z "${CONV_ADDR}" ] && { echo "no convoy_protocol address"; exit 1; }

# ── Hand mission context + cells to the drone; it signs + submits itself ──────
echo
echo "[submit/${SWARM}/${DRONE_ID}] drone signs + submits its own telemetry (in ${MACHINE})"
echo "  mission_id:  ${MISSION_ID}"
echo "  drone_id:    ${DRONE_ID}"
echo "  contract:    ${CONV_ADDR}"
echo "  RPC:         ${RPC_URL}"
echo "  cells_file:  ${CELLS_JSON}"
echo

MSYS_NO_PATHCONV=1 docker exec -i \
    -e CONV_ADDR="${CONV_ADDR}" \
    -e MISSION_ID="${MISSION_ID}" \
    -e DRONE_ID="${DRONE_ID}" \
    -e RPC_URL="${RPC_URL}" \
    -e KEYSTORE_PWD="${KEYSTORE_PWD}" \
    "${MACHINE}" sh /app/submit_telemetry.sh < "${CELLS_JSON}" 2>&1 | tail -15
