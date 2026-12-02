#!/usr/bin/env bash
# =============================================================================
# script4_register-missions.sh (PoC2) — anchor the RoE order on L1 + dispatch
# the L1→L2 open_mission message, then pin the 3 signer identities + program.
#
# Single mission (RoeRegistry pins MISSION_ID = 1), single swarm, 4 nodes.
#   1. RoeRegistry.setRoeProtocolL2(l2Addr)           [owner]   — L1→L2 binding
#   2. RoeRegistry.deploy(spec, nodeAddrs[4], tsStart)[commander]
#        → records the RoE order AND fires core.sendMessageToL2(open_mission)
#   3. RoeRegistry.getSpec(1)                          [read]    — verification log
#   4. RoeVerifier.setNodePubkey(1, nodeId, pubkey) ×3 [owner]   — detector/leader/interceptor
#        (missile = node 4 is the effector, NOT a verdict signer → no pubkey)
#   5. RoeVerifier.setProgram(1, <roe_verify hash>)    [owner]   — pin the circuit
#
# Signer custody (identical model to PoC1):
#   owner     = anvil[0]  → convoy-devops-key   (setRoeProtocolL2, setNodePubkey, setProgram)
#   commander = ship D    → convoy-ship-d-key   (deploy — the RoE order)
#   relay     = ship F    → set in RoeVerifier's constructor by DeployRoeL1, not here
#
# Prereqs:
#   - RoE L1 contracts deployed (script1 deploy-roe-l1)
#   - roe_protocol deployed on convoy-madara-roe (script2 → roe_l2.env)
#   - 4 node accounts minted (script3 → nodes-roe.env)
#   - convoy-prover-api:latest built (PoC2 image: /app/roe_verify.cairo)
# =============================================================================
set -euo pipefail

REPO_ROOT="${HOST_REPO_ROOT:-$(cd "$(dirname "$0")/../../.." && pwd)}"

L1_RPC="${L1_RPC:-http://convoy-tls-devops:18545}"   # → TLS → convoy-tls-shipd → ship-d:8545
PROCEDURE_ID="${PROCEDURE_ID:-1}"                     # "procedure 1" (bump for another place/asset)

LOCAL_ENV="${REPO_ROOT}/LAYER1/poc2/deployments/local.env"

# ── Resolve L1 contract addresses: env var wins, else local.env (ROE_* then the
#    identical deterministic poc1 names), else fail. Registry/Verifier share the
#    same CREATE(owner,nonce) addresses across PoCs, so either name resolves them.
RROE_REGISTRY="${ROE_REGISTRY_ADDR:-}"
RROE_VERIFIER="${ROE_VERIFIER_ADDR:-}"
if [ -f "${LOCAL_ENV}" ]; then
    [ -z "${RROE_REGISTRY}" ] && RROE_REGISTRY=$(grep -E "^export (ROE_REGISTRY_ADDR|REGISTRY_ADDR)=" "${LOCAL_ENV}" | head -1 | cut -d= -f2 | tr -d ' ')
    [ -z "${RROE_VERIFIER}" ] && RROE_VERIFIER=$(grep -E "^export (ROE_VERIFIER_ADDR|CONVOY_VERIFIER_ADDR)=" "${LOCAL_ENV}" | head -1 | cut -d= -f2 | tr -d ' ')
fi
[ -z "${RROE_REGISTRY}" ] && { echo "[register] RoeRegistry addr missing"; exit 1; }
[ -z "${RROE_VERIFIER}" ] && { echo "[register] RoeVerifier addr missing"; exit 1; }

# ── Inputs from earlier steps ────────────────────────────────────────────────
L2_ENV="${REPO_ROOT}/SIMULATOR/poc2/demo/.tmp-l2/roe_l2.env"
NODES_ENV="${REPO_ROOT}/SIMULATOR/poc2/demo/.tmp-l2/nodes-roe.env"
[ -f "${L2_ENV}" ]    || { echo "[register] missing ${L2_ENV} (run script2)"; exit 1; }
[ -f "${NODES_ENV}" ] || { echo "[register] missing ${NODES_ENV} (run script3)"; exit 1; }

roe_l2=$(grep -E "^ROE_PROTOCOL_ADDR=" "${L2_ENV}" | cut -d= -f2 | tr -d ' ')
[ -z "${roe_l2}" ] && { echo "[register] no ROE_PROTOCOL_ADDR in ${L2_ENV}"; exit 1; }

# Node addresses in node_id order (1=detector, 2=leader, 3=interceptor, 4=missile)
get_env() { grep -E "^$1=" "${NODES_ENV}" | head -1 | cut -d= -f2 | tr -d ' '; }
DET_ADDR=$(get_env DETECTOR_ADDR);    DET_PUB=$(get_env DETECTOR_PUBKEY)
LED_ADDR=$(get_env LEADER_ADDR);      LED_PUB=$(get_env LEADER_PUBKEY)
INT_ADDR=$(get_env INTERCEPTOR_ADDR); INT_PUB=$(get_env INTERCEPTOR_PUBKEY)
MSL_ADDR=$(get_env MISSILE_ADDR)
for v in DET_ADDR DET_PUB LED_ADDR LED_PUB INT_ADDR INT_PUB MSL_ADDR; do
    [ -z "${!v}" ] && { echo "[register] ${v} missing from ${NODES_ENV}"; exit 1; }
done

# ── RoE geometry (RoeSpec). MUST stay identical to roe_verify.cairo and to the
#    kill-chain scenario script6 feeds the prover — if they drift, the proof's
#    reported fields won't match the registered order and registerRoeProof
#    reverts at the RoE-field gate. All E7 (degrees·1e7) unless noted.
ASSET_X="${ASSET_X:-150000000}"      # 15°W — protected asset (coalition 3)
ASSET_Y="${ASSET_Y:-370000000}"      # 37°N
EXCL_RADIUS="${EXCL_RADIUS:-830000}" # ~5 nm engagement envelope
DET_RADIUS="${DET_RADIUS:-2000000}"  # ~0.2° detection range
CLOSING_MIN="${CLOSING_MIN:-3000}"   # 30 kn · 100 (knots·100)
IFF_REQUIRED="${IFF_REQUIRED:-1}"    # 1 = IFF mandatory (absence ⇒ hostile)
N_NODES=4
MIN_TRACKS="${MIN_TRACKS:-2}"        # detector reports twice before classification
INTERCEPT_TOL="${INTERCEPT_TOL:-100000}"  # 0.01° BDA tolerance
TIME_WINDOW="${TIME_WINDOW:-360}"    # seconds

# ── cast wrappers (L1), identical custody model to PoC1 script4 ──────────────
CAST() {
    MSYS_NO_PATHCONV=1 docker run --rm --network convoy-l1 \
        --entrypoint cast \
        -v "${REPO_ROOT}/LAYER1/poc2/contracts_solidity:/workspace" -w /workspace \
        ghcr.io/foundry-rs/foundry:latest \
        "$@"
}
ensure_ship_key() {
    local keyvol="$1" pk="$2"
    if MSYS_NO_PATHCONV=1 docker run --rm -v "${keyvol}:/key" \
            --entrypoint sh ghcr.io/foundry-rs/foundry:latest -c 'test -s /key/pk' 2>/dev/null; then
        return 0
    fi
    echo "[register] importing signer key into ship volume ${keyvol} (host never keeps it)"
    printf "%s" "${pk}" | MSYS_NO_PATHCONV=1 docker run --rm -i -v "${keyvol}:/key" \
        --entrypoint sh ghcr.io/foundry-rs/foundry:latest -c 'cat > /key/pk'
}
CAST_SHIP() {
    local keyvol="$1"; shift
    MSYS_NO_PATHCONV=1 docker run --rm --network convoy-l1 \
        -v "${REPO_ROOT}/LAYER1/poc2/contracts_solidity:/workspace" -w /workspace \
        -v "${keyvol}:/key" \
        --entrypoint sh \
        ghcr.io/foundry-rs/foundry:latest \
        -c '[ -s /key/pk ] || { echo "ship key volume empty — run script1_up.sh first" >&2; exit 1; }; PK=$(cat /key/pk); exec cast "$@" --private-key "$PK"' sh "$@"
}

echo
echo "======================================================================"
echo "  RoE procedure ${PROCEDURE_ID} on RoeRegistry ${RROE_REGISTRY}"
echo "  roe_protocol L2: ${roe_l2}"
echo "  nodes: det=${DET_ADDR} led=${LED_ADDR} int=${INT_ADDR} msl=${MSL_ADDR}"
echo "======================================================================"

# ── Step 1: bind the L2 roe_protocol address (owner) ─────────────────────────
echo "[register] step 1: RoeRegistry.setRoeProtocolL2(${roe_l2})"
CAST_SHIP "convoy-devops-key" send "${RROE_REGISTRY}" \
    "setRoeProtocolL2(uint256)" "${roe_l2}" \
    --rpc-url "${L1_RPC}" --legacy 2>&1 | tail -3

# ── Step 2: the commander opens the procedure + fires the L1→L2 open message ──
# RoeSpec field order: assetX, assetY, exclRadius, detRadius, closingMin,
#   iffRequired, nNodes, minTracks, interceptTol  (NO timeWindow).
# nodeAddresses: [detector, leader, interceptor, missile] (node_id 1..4).
spec="(${ASSET_X},${ASSET_Y},${EXCL_RADIUS},${DET_RADIUS},${CLOSING_MIN},${IFF_REQUIRED},${N_NODES},${MIN_TRACKS},${INTERCEPT_TOL})"
nodes="[${DET_ADDR},${LED_ADDR},${INT_ADDR},${MSL_ADDR}]"
echo "[register] step 2: RoeRegistry.openProcedure(${PROCEDURE_ID}, spec, nodes)"
echo "[register]   → also fires the real Starknet core sendMessageToL2(open_procedure)"
CAST_SHIP "convoy-ship-d-key" send "${RROE_REGISTRY}" \
    "openProcedure(uint256,(uint32,uint32,uint32,uint32,uint32,uint8,uint8,uint8,uint32),uint256[4])" \
    "${PROCEDURE_ID}" "${spec}" "${nodes}" \
    --value 0.1ether \
    --rpc-url "${L1_RPC}" --legacy 2>&1 | tail -3

# ── Step 3: read back the registered spec (verification log) ─────────────────
echo "[register] step 3: RoeRegistry.getSpec(${PROCEDURE_ID}):"
CAST call "${RROE_REGISTRY}" \
    "getSpec(uint256)((uint32,uint32,uint32,uint32,uint32,uint8,uint8,uint8,uint32))" \
    "${PROCEDURE_ID}" --rpc-url "${L1_RPC}" 2>&1 | tr '\n' ' '; echo

# ── Step 4: pin the 3 signing node pubkeys on the Verifier (owner) ───────────
# nodeId 1=detector, 2=leader, 3=interceptor. Missile (4) is NOT a signer.
echo "[register] step 4: RoeVerifier.setNodePubkey on ${RROE_VERIFIER}"
set_pub() {  # $1 nodeId  $2 pubkey  $3 label
    echo "[register]   node $1 (${3}) → $2"
    CAST_SHIP "convoy-devops-key" send "${RROE_VERIFIER}" \
        "setNodePubkey(uint256,uint8,uint256)" \
        "${PROCEDURE_ID}" "$1" "$2" \
        --rpc-url "${L1_RPC}" --legacy 2>&1 | tail -2
}
set_pub 1 "${DET_PUB}" detector
set_pub 2 "${LED_PUB}" leader
set_pub 3 "${INT_PUB}" interceptor

# ── Step 5: pin the roe_verify program hash (owner) ──────────────────────────
echo "[register] step 5: RoeVerifier.setProgram(${PROCEDURE_ID}, <program hash>)"
prog_hash=$(MSYS_NO_PATHCONV=1 docker run --rm --entrypoint sh convoy-prover-api-roe:latest -c \
    "cairo-compile /app/roe_verify.cairo --output /tmp/p.json --proof_mode >/dev/null 2>&1 && cairo-hash-program --program /tmp/p.json")
[ -z "${prog_hash}" ] && { echo "[register] failed to compute roe_verify program hash"; exit 1; }
prog_hash="0x$(printf '%064s' "${prog_hash#0x}" | tr ' ' '0')"
echo "[register]   program hash: ${prog_hash}"
CAST_SHIP "convoy-devops-key" send "${RROE_VERIFIER}" \
    "setProgram(uint256,bytes32)" \
    "${PROCEDURE_ID}" "${prog_hash}" \
    --rpc-url "${L1_RPC}" --legacy 2>&1 | tail -2

echo "[register] OK — procedure ${PROCEDURE_ID} opened on L1 + open dispatched + identities/program pinned"