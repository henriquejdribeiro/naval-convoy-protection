#!/usr/bin/env bash
# =============================================================================
# script8 (PoC1) — wait for BOTH swarm proofs to settle on L1, then the commander
# advances the convoy. The corridor-clearance analogue of PoC2's
# "wait proofCount → RoeCommandLog.advance", gated on a DUAL-SAFE convoy.
#
#   1. poll Registry.isDualSafe(1,2) until BOTH α+β proofs land (phase 4b settled)
#      — this is waiting for convoy-prover-api-alpha/bravo to finish Stone
#      prove+submit; a hard prover failure is surfaced without waiting the timeout
#   2. read the gate (isMissionSafe per swarm, isDualSafe, advanceCount)
#   3. if dual-safe -> CommandLog.advance(alpha, bravo, speed)  [commander = ship D]
#   4. read back advanceCount() and confirm it incremented
#
# Usage: script8_advance.sh        (SPEED=100, ALPHA=1, BRAVO=2 by default)
# =============================================================================
set -euo pipefail

REPO_ROOT="${HOST_REPO_ROOT:-$(cd "$(dirname "$0")/../../.." && pwd)}"
L1_RPC="${L1_RPC:-http://convoy-tls-devops:18545}"   # → TLS → convoy-tls-shipd → ship-d:8545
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

# ── cast wrappers (read-only CAST + ship-key-signed CAST_SHIP) ───────────────
CAST() {
    MSYS_NO_PATHCONV=1 docker run --rm --network convoy-l1 \
        --entrypoint cast \
        -v "${REPO_ROOT}/LAYER1/poc1/contracts_solidity:/workspace" -w /workspace \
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
        -v "${REPO_ROOT}/LAYER1/poc1/contracts_solidity:/workspace" -w /workspace \
        -v "${keyvol}:/key" --entrypoint sh \
        ghcr.io/foundry-rs/foundry:latest \
        -c '[ -s /key/pk ] || { echo "commander key volume empty" >&2; exit 1; }; PK=$(cat /key/pk); exec cast "$@" --private-key "$PK"' sh "$@"
}

# ── 1. wait for L1 settlement (both swarms SAFE → isDualSafe) ─────────────────
echo "[advance] waiting for BOTH swarm proofs to settle on L1 (Registry.isDualSafe(${ALPHA},${BRAVO}))…"
settled=0; waited=0
while [ ${waited} -lt ${TIMEOUT_SECS} ]; do
    ds=$(CAST call "${REGISTRY_ADDR}" "isDualSafe(uint256,uint256)(bool)" "${ALPHA}" "${BRAVO}" --rpc-url "${L1_RPC}" || true)
    if [ "${ds}" = "true" ]; then settled=1; break; fi
    # surface a hard prover failure without waiting out the full timeout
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

# ── 2. read the gate ─────────────────────────────────────────────────────────
echo "[advance] L1 settlement:"
echo "    isMissionSafe(${ALPHA})  = $(CAST call "${REGISTRY_ADDR}" "isMissionSafe(uint256)(bool)" "${ALPHA}" --rpc-url "${L1_RPC}")"
echo "    isMissionSafe(${BRAVO})  = $(CAST call "${REGISTRY_ADDR}" "isMissionSafe(uint256)(bool)" "${BRAVO}" --rpc-url "${L1_RPC}")"
echo "    isDualSafe(${ALPHA},${BRAVO}) = ${ds}"
AC0=$(CAST call "${COMMAND_LOG_ADDR}" "advanceCount()(uint256)" --rpc-url "${L1_RPC}")
echo "    advanceCount (before)   = ${AC0}"

# ── 3. advance if dual-safe (commander = ship D) ─────────────────────────────
if [ "${ds}" != "true" ]; then
    echo "[advance] convoy NOT dual-safe on L1 — holding (no advance)"; exit 1
fi
ensure_ship_key convoy-ship-d-key
echo "[advance] dual-safe — commander ordering ADVANCE (speed ${SPEED}, CommandLog ${COMMAND_LOG_ADDR})"
CAST_SHIP convoy-ship-d-key send "${COMMAND_LOG_ADDR}" \
    "advance(uint256,uint256,uint256)" "${ALPHA}" "${BRAVO}" "${SPEED}" \
    --rpc-url "${L1_RPC}" --legacy 2>&1 | tail -3

# ── 4. confirm the command worked (advanceCount incremented) ─────────────────
AC1=$(CAST call "${COMMAND_LOG_ADDR}" "advanceCount()(uint256)" --rpc-url "${L1_RPC}")
echo "[advance] advanceCount (after) = ${AC1}"
if [ "${AC1}" = "${AC0}" ]; then
    echo "[advance] FAILED — advanceCount did not increment (${AC0} → ${AC1})"; exit 1
fi
echo "[advance] DONE — convoy dual-safe + commander advanced (advanceCount ${AC0} → ${AC1})."