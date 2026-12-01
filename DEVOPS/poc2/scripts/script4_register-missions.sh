#!/usr/bin/env bash
# =============================================================================
# register-missions.sh — anchor mission deployment on L1 + dispatch L1→L2
#                        open_mission message via StarknetCore.
#
# For each swarm:
#   1. Reads convoy_protocol L2 address from SIMULATOR/poc1/demo/.tmp-l2/convoy_l2_<swarm>.env
#   2. Reads 5 drone L2 addresses from SIMULATOR/poc1/demo/.tmp-l2/drones-<swarm>.env
#   3. cast send Registry.setConvoyProtocolL2(missionId, l2Addr)
#         signed with the deployer (owner) key
#   4. cast send Registry.deploy(missionId, spec, droneAddresses, tsStart)
#         signed with the commander key
#      → This call ALSO fires StarknetCore.sendMessageToL2(
#            convoy_protocol_l2_addr, OPEN_MISSION_SELECTOR, payload)
#        so the mission is now L1-anchored AND queued for L2 consumption.
#
# Why this is a separate script (not part of docker-compose deploy-l1):
#   Mission deployment needs the L2 convoy_protocol contract addresses
#   and the 5 drone L2 ContractAddresses per swarm. Both come from
#   scripts run AFTER deploy-l1: deploy-l2.sh + generate-drone-accounts.sh.
#   So mission registration moves to its own step that runs late in the
#   bring-up sequence.
#
# Prereqs:
#   - L1 chain up + L1 contracts deployed (docker compose ... deploy-l1)
#   - L2 chains up + convoy_protocol deployed (scripts/deploy-l2.sh)
#   - 5 OZ drone accounts per swarm (scripts/generate-drone-accounts.sh)
#   - LAYER1/poc2/deployments/local.env populated with Registry address (or set
#     REGISTRY_ADDR env var explicitly)
# =============================================================================


# Strict mode — fail fast and loud:
#   -e           exit immediately if any command returns non-zero
#   -u           treat use of an unset variable as an error (catches typos)
#   -o pipefail  a pipeline fails if ANY stage fails, not just the last one
set -euo pipefail


# Absolute path to the repo root (one level up from this script in scripts/).
# Kept absolute — it's passed to `docker run -v "${REPO_ROOT}:/work"` (Docker
# requires an absolute host path) and used to read the SIMULATOR/poc1/demo/.tmp-l2/*.env files
# written by deploy-l2.sh and generate-drone-accounts.sh.
REPO_ROOT="${HOST_REPO_ROOT:-$(cd "$(dirname "$0")/../../.." && pwd)}"

# ── Tunables ──────────────────────────────────────────────────────────────
# Every value is ${VAR:-default}: set the env var to override, else use the
# dev default. This is what lets the script point at a real L1 / real keys
# in production without editing it.
L1_RPC="${L1_RPC:-http://convoy-tls-devops:18545}"   # → TLS → convoy-tls-shipd → ship-d:8545


# Mission start timestamp (unix seconds). The orchestrator exports TS_START (real
# PC time at order issuance) so this and generate-mission.py share ONE value; when
# run standalone it falls back to now. MUST match generate-mission.py or the
# telemetry cells_ts fall outside the time window and fail the time predicate.
TS_START="${TS_START:-$(date +%s)}"

# Resolve contract addresses — env vars win, else LAYER1/poc2/deployments/local.env, else fail.
REGISTRY_ADDR="${REGISTRY_ADDR:-}"
if [ -f "${REPO_ROOT}/LAYER1/poc2/deployments/local.env" ]; then
    [ -z "${REGISTRY_ADDR}" ] && REGISTRY_ADDR=$(grep -E "^export REGISTRY_ADDR="        ${REPO_ROOT}/LAYER1/poc2/deployments/local.env | cut -d= -f2 | tr -d ' ')
fi
[ -z "${REGISTRY_ADDR}" ] && { echo "[register] REGISTRY_ADDR missing"; exit 1; }

CONVOY_VERIFIER_ADDR="${CONVOY_VERIFIER_ADDR:-}"
if [ -f "${REPO_ROOT}/LAYER1/poc2/deployments/local.env" ]; then
    [ -z "${CONVOY_VERIFIER_ADDR}" ] && CONVOY_VERIFIER_ADDR=$(grep -E "^export CONVOY_VERIFIER_ADDR=" "${REPO_ROOT}/LAYER1/poc2/deployments/local.env" | cut -d= -f2 | tr -d ' ')
fi
[ -z "${CONVOY_VERIFIER_ADDR}" ] && { echo "[register] CONVOY_VERIFIER_ADDR missing"; exit 1; }

# ── Per-swarm mission geometry ──────────────────────────────────────────────
# Defines the "area" each swarm must clear: a 2D grid of cells, sliced into
# one vertical strip per drone. These values MUST stay identical to
# generate-mission.py (which makes telemetry that fits)
# (which sends the same spec to L2) — if they drift, good sweeps fail the
# predicates or L1 and L2 disagree on the mission.

declare -A SPEC_ZONE_X=( [alpha]=150000000 [bravo]=130000000 )   # E7 |lon|·1e7: 15°W / 13°W
declare -A SPEC_ZONE_W=( [alpha]=10000000 [bravo]=20000000 )     # E7 width: 1° / 2°
declare -A SPEC_STRIP_WIDTH=( [alpha]=2000000 [bravo]=4000000 )  # E7 = zone_w / 5
declare -A MISSION_ID=( [alpha]=1 [bravo]=2 )

SHARED_ZONE_Y=370000000        # E7 lat·1e7 = 37°N
SHARED_ZONE_H=10000000         # E7 = 1°
SHARED_N_DRONES=5
SHARED_COVERAGE_MIN=950        # permille (bravo needs full 10/10 readings; alpha allows one miss)
SHARED_P_MIN=7000
SHARED_TIME_WINDOW=360

# L1 transaction wrapper — runs `cast` (Foundry's Ethereum CLI) in the foundry
# container, the L1 counterpart to the SK() starkli wrapper.
#   --network convoy-l1  → so --rpc-url http://ship-a:8545 resolves by hostname
#   --entrypoint cast    → run the cast binary DIRECTLY, bypassing /bin/sh -c,
#                          so the parens in the MissionSpec tuple signature
#                          (e.g. deploy(uint256,(bytes32,...),...)) aren't
#                          mangled by the shell — no escaping needed.
#   -v contracts:/workspace → cast can see the repo's contracts dir
CAST() {
    MSYS_NO_PATHCONV=1 docker run --rm --network convoy-l1 \
        --entrypoint cast \
        -v "${REPO_ROOT}/LAYER1/poc2/contracts_solidity:/workspace" -w /workspace \
        ghcr.io/foundry-rs/foundry:latest \
        "$@"
}


# ── Ship-held signer custody (L1) ───────────────────────────────────────────
# The commander key lives in ship D's volume (D = the convoy commander). Ships
# stay with the convoy, so this authority never rides a forward drone and is
# never passed as --private-key on the host command line.

# Import a raw L1 signing key into a ship's volume if absent. Piped via stdin
# (never a host file, never in `ps`); lands only inside the volume. Idempotent.
#   $1 = key volume (e.g. convoy-ship-d-key)   $2 = raw private key (0x…)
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

# Like CAST(), but signs with a key held IN A SHIP'S VOLUME. Reads the raw key
# from /key/pk INSIDE the container and appends --private-key, so the key never
# appears on the host CLI. Args are passed positionally, so the MissionSpec
# tuple's parens survive (no single-string sh parsing).
#   $1 = key volume   $2… = cast args (WITHOUT --private-key)
CAST_SHIP() {
    local keyvol="$1"; shift
    MSYS_NO_PATHCONV=1 docker run --rm --network convoy-l1 \
        -v "${REPO_ROOT}/LAYER1/poc2/contracts_solidity:/workspace" -w /workspace \
        -v "${keyvol}:/key" \
        --entrypoint sh \
        ghcr.io/foundry-rs/foundry:latest \
        -c '[ -s /key/pk ] || { echo "ship key volume empty — run script1_up.sh first" >&2; exit 1; }; PK=$(cat /key/pk); exec cast "$@" --private-key "$PK"' sh "$@"
}

register_swarm() {
    
    # Per-swarm registration. swarm = "alpha" | "bravo".
    local swarm="$1"
    local up="${swarm^^}"

    # Inputs come from earlier pipeline steps:
    #   convoy_l2_<swarm>.env  ← written by deploy-l2.sh            (the L2 contract address)
    #   drones-<swarm>.env     ← written by generate-drone-accounts (the 5 drone addresses)
    local conv_env="${REPO_ROOT}/SIMULATOR/poc1/demo/.tmp-l2/convoy_l2_${swarm}.env"
    local drone_env="${REPO_ROOT}/SIMULATOR/poc1/demo/.tmp-l2/drones-${swarm}.env"

    # Pipeline-order guard: bail if either prior step hasn't run for this swarm.
    [ -f "${conv_env}" ]  || { echo "[register/${swarm}] missing ${conv_env}";  return 1; }
    [ -f "${drone_env}" ] || { echo "[register/${swarm}] missing ${drone_env}"; return 1; }

    # Read this swarm's convoy_protocol L2 address (grep the line, take the value after '=').
    local conv_addr
    conv_addr=$(grep "^CONVOY_PROTOCOL_ADDR_${up}=" "${conv_env}" | cut -d= -f2)
    [ -z "${conv_addr}" ] && { echo "[register/${swarm}] no convoy_protocol address"; return 1; }

    # Collect all 5 drone addresses into an array. Each must be present — if a swarm
    # is only partially provisioned (e.g. 1 of 5 drones), this bails at the missing one.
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

    # ── Compute the expected SWARM AREA hash = Pedersen chain of the 5 drone
    #    areas (A_d = Pedersen(x_start,y_start,width,height,cover_map)). This IS
    #    spec.areaHash — the value Verifier.registerSwarmProof checks the proof's
    #    swarm_hash against. Run in the prover image (has cairo-lang's pedersen);
    #    MUST match safe_area_verify_${swarm}.cairo's fold.
    local area_hash
    area_hash=$(MSYS_NO_PATHCONV=1 docker run --rm --entrypoint python3 \
        convoy-prover-api:latest /app/compute_area_hash.py \
            --swarm       "${swarm}" \
            --zone-x      "${zone_x}" \
            --zone-y      "${SHARED_ZONE_Y}" \
            --strip-width "${strip_width}" \
            --zone-h      "${SHARED_ZONE_H}" \
            --n-drones    "${SHARED_N_DRONES}")
    [ -z "${area_hash}" ] && { echo "[register/${swarm}] failed to compute area hash"; return 1; }
    echo "[register/${swarm}]   area hash: ${area_hash}"

    echo
    echo "[register/${swarm}] mission ${mid} on Registry ${REGISTRY_ADDR}"
    echo "[register/${swarm}]   convoy_protocol L2 addr: ${conv_addr}"
    echo "[register/${swarm}]   drones: ${drone_addrs[*]}"

    # ── Step 1a: bind missionId → L2 contract on the Registry ──────────────
    # Tells the Registry "mission ${mid} lives at L2 contract ${conv_addr}", so
    # the Registry.deploy call below knows which L2 contract to address when it
    # fires the L1→L2 open_mission message. This is the L1→L2 dispatch binding.
    #
    # setConvoyProtocolL2 is onlyOwner → signed with DEPLOYER_PK (the contract
    # owner), NOT the commander key. (Config is the owner's job; the order is
    # the commander's — that comes in step 2.)
    #
    # --legacy: this Clique-PoA geth doesn't seal EIP-1559 (type-2) txs, so send
    # a legacy type-0 tx. 2>&1 | tail -3: keep just the last lines of cast's
    # receipt output.
    echo "[register/${swarm}] step 1a: Registry.setConvoyProtocolL2(${mid}, ${conv_addr})"
    CAST_SHIP "convoy-devops-key" send "${REGISTRY_ADDR}" \
        "setConvoyProtocolL2(uint256,uint256)" \
        "${mid}" "${conv_addr}" \
        --rpc-url "${L1_RPC}" \
        --legacy \
        2>&1 | tail -3

    # ── Build the MissionSpec tuple as a cast literal ──────────────────────
    # cast fills tuple fields POSITIONALLY, so the order here must match
    # Registry.sol's MissionSpec struct exactly — a wrong order silently puts
    # values in the wrong fields (no error, just a corrupt spec on-chain):
    #   (areaHash, zoneX, zoneY, zoneW, zoneH, nDrones, stripWidth,
    #    coverageMin, pMin, timeWindow)
    # Mixes per-swarm values (zone_w, strip_width) with the SHARED_* constants.
    # The parens + commas are why CAST() uses --entrypoint cast (no shell to
    # mangle them).
    local spec="(${area_hash},${zone_x},${SHARED_ZONE_Y},${zone_w},${SHARED_ZONE_H},${SHARED_N_DRONES},${strip_width},${SHARED_COVERAGE_MIN},${SHARED_P_MIN},${SHARED_TIME_WINDOW})"

    # ── Build the uint256[5] drone-addresses literal ───────────────────────
    # The 5 drone addresses as a fixed-size Solidity array: [0x…, 0x…, …].
    # Passed as uint256 because Starknet addresses are felts (>20 bytes), so
    # they don't fit Solidity's `address` (160-bit) — uint256 holds the full
    # value. The [ ] brackets are also why CAST() needs --entrypoint cast.
    local drones="[${drone_addrs[0]},${drone_addrs[1]},${drone_addrs[2]},${drone_addrs[3]},${drone_addrs[4]}]"


    # ── Step 2: deploy the mission — the commander's order + the L1→L2 send ──
    # This single call does TWO things on-chain:
    #   1. Records the mission (spec + drones + ts_start) in the Registry — the
    #      permanent L1 audit anchor: the commander's order, on the base chain.
    #   2. Internally calls StarknetCore.sendMessageToL2(...) — queuing the
    #      L1→L2 open_mission message + emitting LogMessageToL2.
    #
    # Signed with COMMANDER_PK (NOT the owner): steps 1a are owner CONFIG;
    # this is the commander's ORDER. That's the deployer/commander role split.
    #
    # The deploy(...) signature carries the MissionSpec (tuple) — its parens are
    # exactly why CAST() runs via --entrypoint cast.
    #
    # Bridge status: the L1→L2 message goes through each swarm's REAL StarkWare
    #   core (deployed by madara-bootstrapper). Both alpha and bravo run
    #   --sequencer with L1 sync, so Madara auto-consumes open_mission on each
    #   chain from its own core.
    echo "[register/${swarm}] step 2: Registry.deploy(${mid}, spec, drones, ${TS_START})"
    echo "[register/${swarm}]   → also fires the real Starknet core sendMessageToL2(...) → L1→L2 open_mission"
    CAST_SHIP "convoy-ship-d-key" send "${REGISTRY_ADDR}" \
        "deploy(uint256,(bytes32,uint32,uint32,uint32,uint32,uint8,uint32,uint16,uint16,uint64),uint256[5],uint256)" \
        "${mid}" "${spec}" "${drones}" "${TS_START}" \
        --value 0.1ether \
        --rpc-url "${L1_RPC}" \
        --legacy \
        2>&1 | tail -3

    # ── Step 2b: read back the 5 registered per-drone areas (verification log) ──
    # Pulls each drone's on-chain area record and prints it, so every run shows the
    # rectangles the Verifier will check the proof against. Read-only → CAST (no key).
    echo "[register/${swarm}] step 2b: registered per-drone areas (droneAreas):"
    for did in 1 2 3 4 5; do
        local idx=$((did - 1))
        local rec
        rec=$(CAST call "${REGISTRY_ADDR}" \
            "droneAreas(uint256,uint256)(uint32,uint32,uint32,uint32,uint256)" \
            "${mid}" "${idx}" \
            --rpc-url "${L1_RPC}" 2>&1 | tr '\n' ' ')
        echo "[register/${swarm}]   drone ${did}: [xStart yStart width height coverTarget] = ${rec}"
    done

    # ── Step 3: register each drone's STARK-curve pubkey on the convoy Verifier
    #    so registerSafeProof binds the proof's drone_pubkey (9th output) to an
    #    authorised identity. Pubkeys come from generate-drone-accounts.sh.
    #    onlyOwner → DEPLOYER_PK (same authority as setConvoyProtocolL2).
    echo "[register/${swarm}] step 3: registering drone pubkeys on Verifier ${CONVOY_VERIFIER_ADDR}"
    for did in 1 2 3 4 5; do
        local pub
        pub=$(grep "^${up}_DRONE_${did}_PUBKEY=" "${drone_env}" | cut -d= -f2)
        [ -z "${pub}" ] && { echo "[register/${swarm}] no pubkey for drone ${did}"; return 1; }
        echo "[register/${swarm}]   drone ${did} → ${pub}"
        CAST_SHIP "convoy-devops-key" send "${CONVOY_VERIFIER_ADDR}" \
            "setDronePubkey(uint256,uint8,uint256)" \
            "${mid}" "${did}" "${pub}" \
            --rpc-url "${L1_RPC}" \
            --legacy \
            2>&1 | tail -2
    done

    # ── Step 4: pin this swarm's Cairo program hash on the Verifier, so a relay
    #    can't submit the other swarm's (different-sensor) program. The hash is of
    #    the SAME proof_mode-compiled safe_area_verify_<swarm> the prover proves.
    echo "[register/${swarm}] step 4: setSwarmProgram(${mid}, <program hash>)"
    local prog_hash
    prog_hash=$(MSYS_NO_PATHCONV=1 docker run --rm --entrypoint sh convoy-prover-api:latest -c \
        "cairo-compile /app/safe_area_verify_${swarm}.cairo --output /tmp/p.json --proof_mode >/dev/null 2>&1 && cairo-hash-program --program /tmp/p.json")
    [ -z "${prog_hash}" ] && { echo "[register/${swarm}] failed to compute program hash"; return 1; }
    # cairo-hash-program drops leading zeros → pad to a full 32-byte bytes32
    prog_hash="0x$(printf '%064s' "${prog_hash#0x}" | tr ' ' '0')"
    echo "[register/${swarm}]   program hash: ${prog_hash}"
    CAST_SHIP "convoy-devops-key" send "${CONVOY_VERIFIER_ADDR}" \
        "setSwarmProgram(uint256,bytes32)" \
        "${mid}" "${prog_hash}" \
        --rpc-url "${L1_RPC}" \
        --legacy \
        2>&1 | tail -2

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

echo "[register] missions anchored on L1 + L1→L2 open_mission sent through the real Starknet core"
echo "[register] both swarms auto-consume open_mission via their own core (--sequencer L1 sync)"