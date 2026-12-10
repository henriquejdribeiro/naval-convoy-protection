#!/usr/bin/env bash
# =============================================================================
# register-missions.sh — orchestrate mission bring-up. Two roles, cleanly split:
#
#   FACTORY / OWNER (devops, convoy-devops-key) — provisioning/config, run here:
#     • Registry.setConvoyProtocolL2(mid, l2Addr)      (bind L1→L2 destination)
#     • Verifier.setDronePubkey(mid, did, pubkey) ×5   (authorise drone identities)
#     • Verifier.setSwarmProgram(mid, programHash)     (pin the Cairo program)
#     plus the off-chain area-hash / program-hash computes.
#
#   COMMANDER (at sea, convoy-ship-d-key) — the order itself, run INSIDE the
#   commander's own standing container (convoy-commander), each a node action:
#     • LAYER1/poc1/node/register.sh      → Registry.register(...)   (L1 anchor)
#     • LAYER1/poc1/node/open-mission.sh  → Registry.openMission(..) (L1→L2 send)
#   The commander composes+signs with its OWN key and broadcasts through its OWN
#   node (ship-D Besu). This script only provisions (as the factory) and triggers.
#
# Prereqs: L1 up + contracts deployed; L2 up + convoy_protocol deployed; 5 OZ
#   drone accounts per swarm; convoy-commander running (script1); local.env with
#   Registry + Verifier addresses (or REGISTRY_ADDR / CONVOY_VERIFIER_ADDR set).
# =============================================================================
set -euo pipefail

REPO_ROOT="${HOST_REPO_ROOT:-$(cd "$(dirname "$0")/../../.." && pwd)}"

# Factory/owner path (devops → TLS → ship-d) for the owner-key config txs.
L1_RPC="${L1_RPC:-http://convoy-tls-devops:18545}"
# Commander acts on its OWN node; the node actions run against this.
COMMANDER_RPC="${COMMANDER_RPC:-http://ship-d:8545}"
COMMANDER="${COMMANDER:-convoy-commander}"

# Mission start timestamp — orchestrator exports TS_START so this and
# generate-mission.py share ONE value; standalone falls back to now.
TS_START="${TS_START:-$(date +%s)}"

# ── Resolve contract addresses — env wins, else local.env, else fail ─────────
REGISTRY_ADDR="${REGISTRY_ADDR:-}"
CONVOY_VERIFIER_ADDR="${CONVOY_VERIFIER_ADDR:-}"
LOCAL_ENV="${REPO_ROOT}/LAYER1/poc1/deployments/local.env"
if [ -f "${LOCAL_ENV}" ]; then
    [ -z "${REGISTRY_ADDR}" ]        && REGISTRY_ADDR=$(grep -E "^export REGISTRY_ADDR="        "${LOCAL_ENV}" | cut -d= -f2 | tr -d ' ')
    [ -z "${CONVOY_VERIFIER_ADDR}" ] && CONVOY_VERIFIER_ADDR=$(grep -E "^export CONVOY_VERIFIER_ADDR=" "${LOCAL_ENV}" | cut -d= -f2 | tr -d ' ')
fi
[ -z "${REGISTRY_ADDR}" ]        && { echo "[register] REGISTRY_ADDR missing"; exit 1; }
[ -z "${CONVOY_VERIFIER_ADDR}" ] && { echo "[register] CONVOY_VERIFIER_ADDR missing"; exit 1; }

# commander actor must be up (same guard as script8)
docker ps --format '{{.Names}}' | grep -qx "${COMMANDER}" \
    || { echo "[register] commander actor ${COMMANDER} is not running — run script1 first"; exit 1; }

# ── Per-swarm mission geometry — MUST match generate-mission.py ──────────────
declare -A SPEC_ZONE_X=( [alpha]=150000000 [bravo]=130000000 )
declare -A SPEC_ZONE_W=( [alpha]=10000000 [bravo]=20000000 )
declare -A SPEC_STRIP_WIDTH=( [alpha]=2000000 [bravo]=4000000 )
declare -A MISSION_ID=( [alpha]=1 [bravo]=2 )

SHARED_ZONE_Y=370000000
SHARED_ZONE_H=10000000
SHARED_N_DRONES=5
SHARED_COVERAGE_MIN=950
SHARED_P_MIN=7000
SHARED_TIME_WINDOW=360

# ── read-only cast (foundry, no key) — for the registered-area read-back ─────
CAST() {
    MSYS_NO_PATHCONV=1 docker run --rm --network convoy-l1 \
        --entrypoint cast \
        -v "${REPO_ROOT}/LAYER1/poc1/contracts_solidity:/workspace" -w /workspace \
        ghcr.io/foundry-rs/foundry:latest "$@"
}

# ── owner-key signer (FACTORY config) — key in convoy-devops-key, never on CLI ─
CAST_OWNER() {
    MSYS_NO_PATHCONV=1 docker run --rm --network convoy-l1 \
        -v "${REPO_ROOT}/LAYER1/poc1/contracts_solidity:/workspace" -w /workspace \
        -v "convoy-devops-key:/key" \
        --entrypoint sh \
        ghcr.io/foundry-rs/foundry:latest \
        -c '[ -s /key/pk ] || { echo "owner key volume empty — run script1 first" >&2; exit 1; }; PK=$(cat /key/pk); exec cast "$@" --private-key "$PK"' sh "$@"
}

register_swarm() {
    local swarm="$1"
    local up="${swarm^^}"

    local conv_env="${REPO_ROOT}/SIMULATOR/poc1/demo/.tmp-l2/convoy_l2_${swarm}.env"
    local drone_env="${REPO_ROOT}/SIMULATOR/poc1/demo/.tmp-l2/drones-${swarm}.env"
    [ -f "${conv_env}" ]  || { echo "[register/${swarm}] missing ${conv_env}";  return 1; }
    [ -f "${drone_env}" ] || { echo "[register/${swarm}] missing ${drone_env}"; return 1; }

    local conv_addr
    conv_addr=$(grep "^CONVOY_PROTOCOL_ADDR_${up}=" "${conv_env}" | cut -d= -f2)
    [ -z "${conv_addr}" ] && { echo "[register/${swarm}] no convoy_protocol address"; return 1; }

    local drone_addrs=()
    for did in 1 2 3 4 5; do
        local d
        d=$(grep "^${up}_DRONE_${did}_ADDR=" "${drone_env}" | cut -d= -f2)
        [ -z "${d}" ] && { echo "[register/${swarm}] no addr for drone ${did}"; return 1; }
        drone_addrs+=("${d}")
    done

    local mid="${MISSION_ID[$swarm]}"
    local zone_w="${SPEC_ZONE_W[$swarm]}"
    local strip_width="${SPEC_STRIP_WIDTH[$swarm]}"
    local zone_x="${SPEC_ZONE_X[$swarm]}"

    # Expected SWARM AREA hash = Pedersen chain of the 5 drone areas (must match
    # safe_area_verify_<swarm>.cairo); computed in the prover image.
    local area_hash
    area_hash=$(MSYS_NO_PATHCONV=1 docker run --rm --entrypoint python3 \
        convoy-prover-api:latest /app/compute_area_hash.py \
            --swarm "${swarm}" --zone-x "${zone_x}" --zone-y "${SHARED_ZONE_Y}" \
            --strip-width "${strip_width}" --zone-h "${SHARED_ZONE_H}" --n-drones "${SHARED_N_DRONES}")
    [ -z "${area_hash}" ] && { echo "[register/${swarm}] failed to compute area hash"; return 1; }
    echo "[register/${swarm}]   area hash: ${area_hash}"

    echo
    echo "[register/${swarm}] mission ${mid} on Registry ${REGISTRY_ADDR}"
    echo "[register/${swarm}]   convoy_protocol L2 addr: ${conv_addr}"
    echo "[register/${swarm}]   drones: ${drone_addrs[*]}"

    # ── FACTORY step 1a: bind missionId → L2 contract (owner key) ────────────
    echo "[register/${swarm}] factory: Registry.setConvoyProtocolL2(${mid}, ${conv_addr})"
    CAST_OWNER send "${REGISTRY_ADDR}" \
        "setConvoyProtocolL2(uint256,uint256)" "${mid}" "${conv_addr}" \
        --rpc-url "${L1_RPC}" --legacy 2>&1 | tail -3

    # ── Build the MissionSpec tuple + uint256[5] drones literal ──────────────
    # Field order MUST match Registry.sol MissionSpec exactly.
    local spec="(${area_hash},${zone_x},${SHARED_ZONE_Y},${zone_w},${SHARED_ZONE_H},${SHARED_N_DRONES},${strip_width},${SHARED_COVERAGE_MIN},${SHARED_P_MIN},${SHARED_TIME_WINDOW})"
    local drones="[${drone_addrs[0]},${drone_addrs[1]},${drone_addrs[2]},${drone_addrs[3]},${drone_addrs[4]}]"

    # ── COMMANDER action #1: register (L1 anchor) — inside convoy-commander ──
    echo "[register/${swarm}] commander: register(${mid}, spec, drones, ${TS_START})"
    MSYS_NO_PATHCONV=1 docker exec \
        -e REGISTRY_ADDR="${REGISTRY_ADDR}" \
        -e MISSION_ID="${mid}" \
        -e SPEC="${spec}" \
        -e DRONES="${drones}" \
        -e TS_START="${TS_START}" \
        -e L1_RPC="${COMMANDER_RPC}" \
        "${COMMANDER}" sh /node/register.sh

    # ── read back the 5 registered per-drone areas (verification log) ────────
    echo "[register/${swarm}] registered per-drone areas (droneAreas):"
    for did in 1 2 3 4 5; do
        local idx=$((did - 1))
        local rec
        rec=$(CAST call "${REGISTRY_ADDR}" \
            "droneAreas(uint256,uint256)(uint32,uint32,uint32,uint32,uint256)" \
            "${mid}" "${idx}" --rpc-url "${L1_RPC}" 2>&1 | tr '\n' ' ')
        echo "[register/${swarm}]   drone ${did}: [xStart yStart width height coverTarget] = ${rec}"
    done

    # ── FACTORY step 3: register each drone's STARK-curve pubkey (owner key) ──
    echo "[register/${swarm}] factory: setDronePubkey on Verifier ${CONVOY_VERIFIER_ADDR}"
    for did in 1 2 3 4 5; do
        local pub
        pub=$(grep "^${up}_DRONE_${did}_PUBKEY=" "${drone_env}" | cut -d= -f2)
        [ -z "${pub}" ] && { echo "[register/${swarm}] no pubkey for drone ${did}"; return 1; }
        echo "[register/${swarm}]   drone ${did} → ${pub}"
        CAST_OWNER send "${CONVOY_VERIFIER_ADDR}" \
            "setDronePubkey(uint256,uint8,uint256)" "${mid}" "${did}" "${pub}" \
            --rpc-url "${L1_RPC}" --legacy 2>&1 | tail -2
    done

    # ── FACTORY step 4: pin this swarm's Cairo program hash (owner key) ───────
    echo "[register/${swarm}] factory: setSwarmProgram(${mid}, <program hash>)"
    local prog_hash
    prog_hash=$(MSYS_NO_PATHCONV=1 docker run --rm --entrypoint sh convoy-prover-api:latest -c \
        "cairo-compile /app/safe_area_verify_${swarm}.cairo --output /tmp/p.json --proof_mode >/dev/null 2>&1 && cairo-hash-program --program /tmp/p.json")
    [ -z "${prog_hash}" ] && { echo "[register/${swarm}] failed to compute program hash"; return 1; }
    prog_hash="0x$(printf '%064s' "${prog_hash#0x}" | tr ' ' '0')"
    echo "[register/${swarm}]   program hash: ${prog_hash}"
    CAST_OWNER send "${CONVOY_VERIFIER_ADDR}" \
        "setSwarmProgram(uint256,bytes32)" "${mid}" "${prog_hash}" \
        --rpc-url "${L1_RPC}" --legacy 2>&1 | tail -2

    # ── COMMANDER action #2: open mission (L1→L2 send) — inside convoy-commander ─
    echo "[register/${swarm}] commander: openMission(${mid}) → L1→L2 open_mission"
    MSYS_NO_PATHCONV=1 docker exec \
        -e REGISTRY_ADDR="${REGISTRY_ADDR}" \
        -e MISSION_ID="${mid}" \
        -e L1_RPC="${COMMANDER_RPC}" \
        -e FEE="0.1ether" \
        "${COMMANDER}" sh /node/open-mission.sh

    echo "[register/${swarm}] OK"
}

# ── Arg parsing ─────────────────────────────────────────────────────────────
SWARM_FILTER="both"
while [ $# -gt 0 ]; do
    case "$1" in
        --swarm) SWARM_FILTER="$2"; shift 2 ;;
        --swarm=*) SWARM_FILTER="${1#--swarm=}"; shift ;;
        *) echo "[register] unknown arg: $1"; exit 2 ;;
    esac
done

case "${SWARM_FILTER}" in
    alpha) register_swarm alpha ;;
    bravo) register_swarm bravo ;;
    both)
        register_swarm alpha
        register_swarm bravo
        ;;
    *) echo "[register] --swarm must be alpha | bravo | both"; exit 2 ;;
esac

echo "[register] missions anchored on L1 (commander register) + L1→L2 open_mission sent (commander openMission)"
echo "[register] both swarms auto-consume open_mission via their own core (--sequencer L1 sync)"
