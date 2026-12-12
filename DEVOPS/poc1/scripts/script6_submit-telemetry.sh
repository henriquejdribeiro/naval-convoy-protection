#!/usr/bin/env bash
# =============================================================================
# script6_submit-telemetry.sh — tell ONE drone to submit its own telemetry.
#
# Usage:
#   ./DEVOPS/poc1/scripts/script6_submit-telemetry.sh <swarm> <drone_id> <cells.json>
#
# This script is a THIN ORCHESTRATOR. It only:
#   1. resolves the mission context (which mission, which convoy_protocol
#      address, which L2 RPC) for <swarm>/<drone_id>, and
#   2. hands that context (env) to the drone's OWN machine container, which runs
#      LAYER2/poc1/node/submit_telemetry.sh to read its mounted fixture, gate on
#      L2 registration, STAMP it with the mission's ts_start (read from L2),
#      sign + submit.
#
# Phase 3 (final) — NO data push and NO scenario selection here. Each drone has
# exactly ONE fixture MOUNTED read-only into its container from the node layer at
# a fixed path:  /mission/cells.json  (docker-compose.l2.yml resolves
# ./LAYER2/poc1/scenarios/${CONVOY_SCENARIO}/<sw>_<id>.json at bring-up). The
# drone flies the single mission the factory loaded onto it — the operator never
# touches, copies or chooses telemetry; this script just triggers the drone.
#
# Vanished drones carry a {"vanished": true} marker fixture; the drone reads it
# and stands down (no submit) — that swarm then HOLDs for lack of its telemetry.
# =============================================================================

set -euo pipefail

REPO_ROOT="${HOST_REPO_ROOT:-$(cd "$(dirname "$0")/../../.." && pwd)}"
RPC_VERSION="0.8.1"
KEYSTORE_PWD="convoy"
CELLS_MOUNT="/mission/cells.json"     # fixed in-container path of the mounted fixture

# ── Arg parsing ─────────────────────────────────────────────────────────────
if [ $# -lt 3 ]; then
    echo "usage: $0 <swarm> <drone_id> <cells.json>" >&2
    exit 2
fi
SWARM="$1"
DRONE_ID="$2"
CELLS_JSON="$3"                        # host path (for logging + a sanity check)

case "${SWARM}" in alpha|bravo) ;; *) echo "swarm must be alpha|bravo"; exit 2;; esac
if ! [[ "${DRONE_ID}" =~ ^[1-5]$ ]]; then
    echo "drone_id must be 1..5" >&2; exit 2
fi
# Sanity: the mounted fixture should exist on the host (with markers, always true).
[ -f "${CELLS_JSON}" ] || { echo "[submit/${SWARM}/${DRONE_ID}] no fixture (${CELLS_JSON}) — nothing mounted, skipping"; exit 0; }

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

echo
echo "[submit/${SWARM}/${DRONE_ID}] drone signs + submits its own telemetry (in ${MACHINE})"
echo "  mission_id:  ${MISSION_ID}"
echo "  drone_id:    ${DRONE_ID}"
echo "  contract:    ${CONV_ADDR}"
echo "  RPC:         ${RPC_URL}"
echo "  cells_file:  ${CELLS_MOUNT}  (mission fixture mounted read-only at boot)"
echo

# The drone reads its OWN mounted fixture (CELLS_SRC), gates, stamps, signs, submits.
MSYS_NO_PATHCONV=1 docker exec \
    -e CONV_ADDR="${CONV_ADDR}" \
    -e MISSION_ID="${MISSION_ID}" \
    -e DRONE_ID="${DRONE_ID}" \
    -e RPC_URL="${RPC_URL}" \
    -e KEYSTORE_PWD="${KEYSTORE_PWD}" \
    -e CELLS_SRC="${CELLS_MOUNT}" \
    "${MACHINE}" sh /app/submit_telemetry.sh 2>&1 | tail -18
