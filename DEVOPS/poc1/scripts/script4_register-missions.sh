#!/usr/bin/env bash
# =============================================================================
# register-missions.sh — orchestrate mission bring-up. Pure trigger shim now:
# it resolves context and execs the actors. No throwaway `docker run` anywhere.
#
#   FACTORY / OWNER (convoy-deploy-l1, convoy-devops-key) — provisioning/config,
#   run as a node action INSIDE the standing L1-factory actor:
#     • DEVOPS/poc1/node/set-mission-config.sh →
#         Registry.setConvoyProtocolL2(mid, l2Addr)
#         Verifier.setDronePubkey(mid, did, pubkey) ×5
#         Verifier.setSwarmProgram(mid, programHash)
#
#   FACTORY / PROOF (convoy-deployer-mission, prover-api image) — the two
#   off-chain mission hashes, computed on the ops node by exec'ing the factory's
#   OWN offline proof-toolkit (Cairo-0 cairo-compile/cairo-hash-program + the
#   safe_area_verify_<swarm>.cairo circuits + compute_area_hash.py). The factory
#   derives its own provisioning data — it does not reach into a swarm's prover.
#
#   COMMANDER (at sea, convoy-ship-d-key) — the L1 mission anchor, run INSIDE the
#   commander's own standing container (convoy-commander) as a node action:
#     • LAYER1/poc1/node/register.sh      → Registry.register(...)   (L1 anchor)
#   openMission (the L1→L2 LAUNCH) is NO LONGER here — it is AUTONOMOUS: the
#   commander's own LAYER1/poc1/node/watch-open.sh fires it once it sees the
#   mission registered + configured (the 2nd commander button; pairs with
#   watch-advance). No host exec.
#
# Prereqs: L1 up + contracts deployed; L2 up + convoy_protocol deployed; 5 OZ
#   drone accounts per swarm; convoy-commander + convoy-deploy-l1 running
#   (script1); local.env with Registry + Verifier addresses.
# =============================================================================
set -euo pipefail

REPO_ROOT="${HOST_REPO_ROOT:-$(cd "$(dirname "$0")/../../.." && pwd)}"

# Factory/owner path (deploy-l1 → TLS → ship-d) for the owner-key config txs.
L1_RPC="${L1_RPC:-http://convoy-tls-devops:18545}"
# Commander acts on its OWN node; the node actions run against this.
COMMANDER_RPC="${COMMANDER_RPC:-http://ship-d:8545}"
COMMANDER="${COMMANDER:-convoy-commander}"
FACTORY_L1="${FACTORY_L1:-convoy-deploy-l1}"
HASH_ACTOR="${HASH_ACTOR:-convoy-deployer-mission}"

# Mission start timestamp — orchestrator exports TS_START so this and
# generate-mission.py share ONE value; standalone falls back to now.
TS_START="${TS_START:-$(date +%s)}"

# ── Resolve contract addresses — env wins, else local.env, else fail ─────────
REGISTRY_ADDR="${REGISTRY_ADDR:-}"
CONVOY_VERIFIER_ADDR="${CONVOY_VERIFIER_ADDR:-}"
# Addresses from the deploy record (dynamic since the fresh deployer, B2); env wins.
REC="$(MSYS_NO_PATHCONV=1 docker run --rm -v convoy-l1-deployments:/deploy:ro --entrypoint cat ghcr.io/foundry-rs/foundry:latest /deploy/addresses.env 2>/dev/null)"
[ -z "${REGISTRY_ADDR}" ]        && REGISTRY_ADDR=$(printf '%s\n' "$REC"        | grep -E "^export REGISTRY_ADDR="        | cut -d= -f2 | tr -d ' ')
[ -z "${CONVOY_VERIFIER_ADDR}" ] && CONVOY_VERIFIER_ADDR=$(printf '%s\n' "$REC" | grep -E "^export CONVOY_VERIFIER_ADDR=" | cut -d= -f2 | tr -d ' ')
[ -z "${REGISTRY_ADDR}" ]        && { echo "[register] REGISTRY_ADDR missing"; exit 1; }
[ -z "${CONVOY_VERIFIER_ADDR}" ] && { echo "[register] CONVOY_VERIFIER_ADDR missing"; exit 1; }

# ── bring up the factory's offline proof-toolkit actor (mission-hash compute) ─
# Standing prover-api container on the ops node; script4 owns it (so a standalone
# re-run works too). The prover image already exists by now ([3/4] built it).
echo "[register] ensuring the factory proof-toolkit (${HASH_ACTOR}) is up"
MSYS_NO_PATHCONV=1 docker compose --project-directory . \
    -f DEVOPS/poc1/docker-compose.devops.yml --profile deploy-l2 \
    up -d "${HASH_ACTOR}" >/dev/null 2>&1 || true

# actors must be up (same guard style as script8)
for actor in "${COMMANDER}" "${FACTORY_L1}" "${HASH_ACTOR}"; do
    tries=0
    until docker ps --format '{{.Names}}' | grep -qx "${actor}"; do
        tries=$((tries + 1)); [ "${tries}" -gt 15 ] && { echo "[register] actor ${actor} is not running — run script1 first"; exit 1; }
        sleep 1
    done
done

# ── Per-swarm mission geometry — MUST match generate-mission.py ──────────────
declare -A SPEC_ZONE_X=( [alpha]=1640000000 [bravo]=1650000000 )   # +180° bias: real -16° / -15° W (SW corners)
declare -A SPEC_ZONE_W=( [alpha]=10000000 [bravo]=20000000 )
declare -A SPEC_STRIP_WIDTH=( [alpha]=2000000 [bravo]=4000000 )
declare -A MISSION_ID=( [alpha]=1 [bravo]=2 )

SHARED_ZONE_Y=1270000000   # +90° bias: real 37° N
SHARED_ZONE_H=10000000
SHARED_N_DRONES=5
SHARED_COVERAGE_MIN=950
SHARED_P_MIN=7000
SHARED_TIME_WINDOW=1500

# read-only cast via the standing factory actor (no key needed for a call)
factory_call() {
    MSYS_NO_PATHCONV=1 docker exec "${FACTORY_L1}" \
        cast call "$@" --rpc-url "${L1_RPC}"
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
    local drone_pubs=()
    for did in 1 2 3 4 5; do
        local d p
        d=$(grep "^${up}_DRONE_${did}_ADDR=" "${drone_env}" | cut -d= -f2)
        p=$(grep "^${up}_DRONE_${did}_PUBKEY=" "${drone_env}" | cut -d= -f2)
        [ -z "${d}" ] && { echo "[register/${swarm}] no addr for drone ${did}"; return 1; }
        [ -z "${p}" ] && { echo "[register/${swarm}] no pubkey for drone ${did}"; return 1; }
        drone_addrs+=("${d}")
        drone_pubs+=("${p}")
    done

    local mid="${MISSION_ID[$swarm]}"
    local zone_w="${SPEC_ZONE_W[$swarm]}"
    local strip_width="${SPEC_STRIP_WIDTH[$swarm]}"
    local zone_x="${SPEC_ZONE_X[$swarm]}"

    # ── context: area hash — Pedersen chain of the 5 drone areas (must match
    #    safe_area_verify_<swarm>.cairo). Computed in the FACTORY proof-toolkit. ─
    local area_hash
    area_hash=$(MSYS_NO_PATHCONV=1 docker exec "${HASH_ACTOR}" \
        python3 /app/compute_area_hash.py \
            --swarm "${swarm}" --zone-x "${zone_x}" --zone-y "${SHARED_ZONE_Y}" \
            --strip-width "${strip_width}" --zone-h "${SHARED_ZONE_H}" --n-drones "${SHARED_N_DRONES}")
    [ -z "${area_hash}" ] && { echo "[register/${swarm}] failed to compute area hash"; return 1; }
    echo "[register/${swarm}]   area hash: ${area_hash}"

    # ── context: program hash of this swarm's Cairo circuit (factory proof-toolkit) ─
    local prog_hash
    prog_hash=$(MSYS_NO_PATHCONV=1 docker exec "${HASH_ACTOR}" sh -c \
        "cairo-compile /app/safe_area_verify_${swarm}.cairo --output /tmp/p.json --proof_mode >/dev/null 2>&1 && cairo-hash-program --program /tmp/p.json")
    [ -z "${prog_hash}" ] && { echo "[register/${swarm}] failed to compute program hash"; return 1; }
    prog_hash="0x$(printf '%064s' "${prog_hash#0x}" | tr ' ' '0')"
    echo "[register/${swarm}]   program hash: ${prog_hash}"

    echo
    echo "[register/${swarm}] mission ${mid} on Registry ${REGISTRY_ADDR}"
    echo "[register/${swarm}]   convoy_protocol L2 addr: ${conv_addr}"
    echo "[register/${swarm}]   drones: ${drone_addrs[*]}"

    # ── FACTORY: bind L2 + authorise pubkeys + pin program (one node action) ──
    echo "[register/${swarm}] factory: set-mission-config (L2 binding + 5 pubkeys + program)"
    MSYS_NO_PATHCONV=1 docker exec \
        -e L1_RPC="${L1_RPC}" \
        -e REGISTRY_ADDR="${REGISTRY_ADDR}" \
        -e VERIFIER_ADDR="${CONVOY_VERIFIER_ADDR}" \
        -e MID="${mid}" \
        -e CONV_ADDR="${conv_addr}" \
        -e PROG_HASH="${prog_hash}" \
        -e PUBKEY_1="${drone_pubs[0]}" \
        -e PUBKEY_2="${drone_pubs[1]}" \
        -e PUBKEY_3="${drone_pubs[2]}" \
        -e PUBKEY_4="${drone_pubs[3]}" \
        -e PUBKEY_5="${drone_pubs[4]}" \
        "${FACTORY_L1}" sh /node/set-mission-config.sh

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

    # ── read back the 5 registered per-drone areas (via the factory actor) ───
    echo "[register/${swarm}] registered per-drone areas (droneAreas):"
    for did in 1 2 3 4 5; do
        local idx=$((did - 1))
        local rec
        rec=$(factory_call "${REGISTRY_ADDR}" \
            "droneAreas(uint256,uint256)(uint32,uint32,uint32,uint32,uint256)" \
            "${mid}" "${idx}" 2>&1 | tr '\n' ' ')
        echo "[register/${swarm}]   drone ${did}: [xStart yStart width height coverTarget] = ${rec}"
    done

    # ── open_mission is now AUTONOMOUS — the commander's own watch-open.sh fires
    #    Registry.openMission itself once it sees this mission registered +
    #    configured on L1. script4 no longer execs it (the 2nd commander button). ─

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

echo "[register] missions anchored on L1 (commander register) + config pinned (factory)"
echo "[register] open_mission is AUTONOMOUS — the commander's watch-open.sh fires openMission itself once each mission is registered + configured (no host trigger)"
