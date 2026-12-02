#!/usr/bin/env bash
# =============================================================================
# script8 (PoC2) — wait for the RoE verdict to settle on L1, then the commander
# advances the protected asset. The force-protection analogue of PoC1's
# "read isDualSafe → CommandLog.advance", but gated on a neutralised procedure.
#
#   1. poll RoeVerifier.proofCount until the proof lands (phase 4b settled) —
#      this is waiting for convoy-prover-api-roe to finish the Stone prove+submit
#   2. read the gate (proofCount, neutralisedCount, swarm_hash)
#   3. if neutralised -> RoeRegistry.advance(procedureId, steps)  [commander]
#
# Usage: script8_advance.sh        (STEPS=100, PROCEDURE_ID=1 by default)
# =============================================================================
set -euo pipefail

REPO_ROOT="${HOST_REPO_ROOT:-$(cd "$(dirname "$0")/../../.." && pwd)}"
L1_RPC="${L1_RPC:-http://convoy-tls-devops:18545}"
PROCEDURE_ID="${PROCEDURE_ID:-1}"
STEPS="${STEPS:-100}"
PROVER="convoy-prover-api-roe"
TIMEOUT_SECS="${TIMEOUT_SECS:-1200}"   # Stone proving takes minutes

LOCAL_ENV="${REPO_ROOT}/LAYER1/poc2/deployments/local.env"
RROE_REGISTRY="${ROE_REGISTRY_ADDR:-}"
RROE_VERIFIER="${ROE_VERIFIER_ADDR:-}"
if [ -f "${LOCAL_ENV}" ]; then
    [ -z "${RROE_REGISTRY}" ] && RROE_REGISTRY=$(grep -E "^export (ROE_REGISTRY_ADDR|REGISTRY_ADDR)=" "${LOCAL_ENV}" | head -1 | cut -d= -f2 | tr -d ' ')
    [ -z "${RROE_VERIFIER}" ] && RROE_VERIFIER=$(grep -E "^export (ROE_VERIFIER_ADDR|CONVOY_VERIFIER_ADDR)=" "${LOCAL_ENV}" | head -1 | cut -d= -f2 | tr -d ' ')
fi
[ -z "${RROE_REGISTRY}" ] && { echo "[advance] RoeRegistry addr missing"; exit 1; }
[ -z "${RROE_VERIFIER}" ] && { echo "[advance] RoeVerifier addr missing"; exit 1; }

# ── command-log address (poc1-style CommandLog at nonce 2) ──
RROE_CMDLOG="${ROE_COMMAND_LOG_ADDR:-}"
if [ -f "${LOCAL_ENV}" ]; then
    [ -z "${RROE_CMDLOG}" ] && RROE_CMDLOG=$(grep -E "^export (ROE_COMMAND_LOG_ADDR|COMMAND_LOG_ADDR)=" "${LOCAL_ENV}" | head -1 | cut -d= -f2 | tr -d ' ')
fi
[ -z "${RROE_CMDLOG}" ] && RROE_CMDLOG=0x9fE46736679d2D9a65F0992F2272dE9f3c7fa6e0

CAST() {
    MSYS_NO_PATHCONV=1 docker run --rm --network convoy-l1 \
        --entrypoint cast \
        -v "${REPO_ROOT}/LAYER1/poc2/contracts_solidity:/workspace" -w /workspace \
        ghcr.io/foundry-rs/foundry:latest "$@" 2>/dev/null | tr -d '[:space:]'
}
ensure_ship_key() {
    local keyvol="$1"
    MSYS_NO_PATHCONV=1 docker run --rm -v "${keyvol}:/key" \
        --entrypoint sh ghcr.io/foundry-rs/foundry:latest -c 'test -s /key/pk' 2>/dev/null \
        || { echo "[advance] commander key volume ${keyvol} empty — run script1 first"; exit 1; }
}
CAST_SHIP() {
    local keyvol="$1"; shift
    MSYS_NO_PATHCONV=1 docker run --rm --network convoy-l1 \
        -v "${REPO_ROOT}/LAYER1/poc2/contracts_solidity:/workspace" -w /workspace \
        -v "${keyvol}:/key" --entrypoint sh \
        ghcr.io/foundry-rs/foundry:latest \
        -c '[ -s /key/pk ] || { echo "commander key volume empty" >&2; exit 1; }; PK=$(cat /key/pk); exec cast "$@" --private-key "$PK"' sh "$@"
}

# ── 1. wait for L1 settlement (proofCount >= 1) ──────────────────────────────
echo "[advance] waiting for the RoE proof to settle on L1 (RoeVerifier.proofCount>=1)…"
settled=0; waited=0
while [ ${waited} -lt ${TIMEOUT_SECS} ]; do
    pc=$(CAST call "${RROE_VERIFIER}" "proofCount()(uint256)" --rpc-url "${L1_RPC}" || true)
    if [ -n "${pc}" ] && [ "${pc}" != "0" ]; then settled=1; break; fi
    # surface a hard prover failure without waiting out the full timeout
    if docker exec "${PROVER}" sh -c 'test -f /proofs/submit_log.txt' 2>/dev/null \
       && docker exec "${PROVER}" sh -c 'grep -qE "SUBMISSION FAILED|verification: FAILED|reverted" /proofs/submit_log.txt' 2>/dev/null; then
        echo "[advance] prover reported a failure:"; docker exec "${PROVER}" sh -c 'tail -20 /proofs/submit_log.txt' 2>/dev/null || true
        exit 1
    fi
    sleep 10; waited=$((waited + 10))
done
if [ ${settled} -ne 1 ]; then
    echo "[advance] timed out after ${TIMEOUT_SECS}s — last prover logs:"
    docker logs --tail 40 "${PROVER}" 2>&1 || true
    exit 1
fi

# ── 2. read the gate ─────────────────────────────────────────────────────────
nc=$(CAST call "${RROE_REGISTRY}" "neutralisedCount(uint256)(uint256)" "${PROCEDURE_ID}" --rpc-url "${L1_RPC}")
echo "[advance] L1 settlement for procedure ${PROCEDURE_ID}:"
echo "    proofCount          = ${pc}"
echo "    neutralisedCount    = ${nc}"
if [ -n "${nc}" ] && [ "${nc}" != "0" ]; then
    echo "    swarm_hash[0]       = $(CAST call "${RROE_REGISTRY}" "neutralisedAt(uint256,uint256)(bytes32)" "${PROCEDURE_ID}" 0 --rpc-url "${L1_RPC}")"
fi

# ── 3. advance if neutralised (commander = ship D) ───────────────────────────
if [ -z "${nc}" ] || [ "${nc}" = "0" ]; then
    echo "[advance] procedure NOT neutralised on L1 — holding (no advance)"; exit 1
fi
ensure_ship_key convoy-ship-d-key
echo "[advance] threat neutralised — commander advancing the asset ${STEPS} (RoeCommandLog ${RROE_CMDLOG})"
CAST_SHIP convoy-ship-d-key send "${RROE_CMDLOG}" \
    "advance(uint256,uint256)" "${PROCEDURE_ID}" "${STEPS}" \
    --rpc-url "${L1_RPC}" --legacy 2>&1 | tail -3
echo "[advance] advanceCount = $(CAST call "${RROE_CMDLOG}" "advanceCount()(uint256)" --rpc-url "${L1_RPC}")"
echo "[advance] DONE — procedure ${PROCEDURE_ID} settled + commander advanced."