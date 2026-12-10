#!/usr/bin/env bash
# =============================================================================
# script8 (PoC1) — thin SENSING shim. Stands in for an L1 event we don't have
# yet: the eventual trigger is a DualSafe event, but until then the orchestrator
# polls for it. Its whole job is:
#     wait until both swarm proofs settle (Registry.isDualSafe)  →  trigger the
#     commander's own node action.
#
# It owns NO contract tooling of its own — the read is done with the commander's
# cast (docker exec), and the write is the commander acting for itself inside
# convoy-commander (compose+sign ADVANCE with its own key, broadcast through its
# own node, ship-D Besu). The only thing that genuinely belongs to the
# orchestrator is the prover-failure early-exit, which needs the docker socket
# (the commander has none) to peek at the prover containers.
#
# Usage: script8_advance.sh        (SPEED=100, ALPHA=1, BRAVO=2 by default)
# =============================================================================
set -euo pipefail

REPO_ROOT="${HOST_REPO_ROOT:-$(cd "$(dirname "$0")/../../.." && pwd)}"
RPC="${COMMANDER_RPC:-http://ship-d:8545}"   # read + act on the commander's OWN node
COMMANDER="${COMMANDER:-convoy-commander}"
ALPHA="${ALPHA_MISSION_ID:-1}"
BRAVO="${BRAVO_MISSION_ID:-2}"
SPEED="${SPEED:-100}"                                 # 100 = full ahead (any non-zero ok)
TIMEOUT_SECS="${TIMEOUT_SECS:-1200}"                  # Stone proving (×2 swarms) takes minutes
PROVERS="${PROVERS:-convoy-prover-api-alpha convoy-prover-api-bravo}"

LOCAL_ENV="${REPO_ROOT}/LAYER1/poc1/deployments/local.env"

# ── Resolve contract addresses — env vars win, else local.env, else fail ─────
REGISTRY_ADDR="${REGISTRY_ADDR:-}"
COMMAND_LOG_ADDR="${COMMAND_LOG_ADDR:-}"
if [ -f "${LOCAL_ENV}" ]; then
    [ -z "${REGISTRY_ADDR}" ]    && REGISTRY_ADDR=$(grep -E "^export REGISTRY_ADDR="    "${LOCAL_ENV}" | head -1 | cut -d= -f2 | tr -d ' "')
    [ -z "${COMMAND_LOG_ADDR}" ] && COMMAND_LOG_ADDR=$(grep -E "^export COMMAND_LOG_ADDR=" "${LOCAL_ENV}" | head -1 | cut -d= -f2 | tr -d ' "')
fi
[ -z "${REGISTRY_ADDR}" ]    && { echo "[advance] REGISTRY_ADDR missing";    exit 1; }
[ -z "${COMMAND_LOG_ADDR}" ] && { echo "[advance] COMMAND_LOG_ADDR missing"; exit 1; }

docker ps --format '{{.Names}}' | grep -qx "${COMMANDER}" \
    || { echo "[advance] commander actor ${COMMANDER} is not running — run script1 first"; exit 1; }

# ── SENSE: wait for L1 settlement (isDualSafe), polled with the commander's cast ─
echo "[advance] waiting for BOTH swarm proofs to settle on L1 (Registry.isDualSafe(${ALPHA},${BRAVO}))…"
settled=0; waited=0
while [ ${waited} -lt ${TIMEOUT_SECS} ]; do
    ds=$(MSYS_NO_PATHCONV=1 docker exec "${COMMANDER}" \
         cast call "${REGISTRY_ADDR}" "isDualSafe(uint256,uint256)(bool)" "${ALPHA}" "${BRAVO}" \
         --rpc-url "${RPC}" 2>/dev/null | tr -d '[:space:]' || true)
    if [ "${ds}" = "true" ]; then settled=1; break; fi
    # orchestrator-only: surface a hard prover failure without waiting the full timeout
    for P in ${PROVERS}; do
        if docker exec "${P}" sh -c 'test -f /proofs/submit_log.txt' 2>/dev/null \
           && docker exec "${P}" sh -c 'grep -qE "SUBMISSION FAILED|verification: FAILED|reverted" /proofs/submit_log.txt' 2>/dev/null; then
            echo "[advance] prover ${P} reported a failure:"; docker exec "${P}" sh -c 'tail -20 /proofs/submit_log.txt' 2>/dev/null || true
            exit 1
        fi
    done
    sleep 10; waited=$((waited + 10))
done
if [ ${settled} -ne 1 ]; then
    echo "[advance] timed out after ${TIMEOUT_SECS}s — last prover logs:"
    for P in ${PROVERS}; do echo "---- ${P} ----"; docker logs --tail 25 "${P}" 2>&1 || true; done
    exit 1
fi

# ── TRIGGER: the commander acts from its OWN standing container ──────────────
#    (reads gate, re-verifies dual-safe, composes+signs ADVANCE with its own
#     key, broadcasts through its own node). Orchestrator only triggers.
MSYS_NO_PATHCONV=1 docker exec \
    -e REGISTRY_ADDR="${REGISTRY_ADDR}" \
    -e COMMAND_LOG_ADDR="${COMMAND_LOG_ADDR}" \
    -e L1_RPC="${RPC}" \
    -e ALPHA="${ALPHA}" -e BRAVO="${BRAVO}" -e SPEED="${SPEED}" \
    "${COMMANDER}" sh /node/advance.sh
