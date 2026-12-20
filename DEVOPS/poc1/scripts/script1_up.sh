#!/usr/bin/env bash
# =============================================================================
# up.sh — bring the full convoy stack online in one command.
#
# Composes the four bring-up phases that every demo / dev session needs:
#
#   [1/4] L1 chain          6 Hyperledger Besu ships (PoA) + wire-mesh
#   [2/4] L1 contracts      Registry, Verifier, CommandLog
#                           (deterministic anvil-style addresses on a fresh
#                            chain — match LAYER1/poc1/deployments/local.env)
#   [3/4] L2 stack          10 Madara nodes (1 sequencer + 4 --full followers
#                           per swarm) + 2 leader pathfinders + 2 prover APIs
#   [4/4] Debugger          Dozzle log viewer at http://localhost:8888,
#                           sidebar grouped by drone hardware (Alpha 1..5,
#                           Bravo 1..5, L1 fleet)
#
# Healthcheck-gated: each phase blocks on its dependencies coming up before
# moving on. Re-running the script is safe — `docker compose up -d` is
# idempotent and the healthchecks short-circuit if everything's already up.
#
# Usage:
#   ./DEVOPS/poc1/scripts/script1_up.sh                  # bring up everything including Dozzle
#   ./DEVOPS/poc1/scripts/script1_up.sh --no-debugger    # skip Dozzle (saves a container)
#
# After this exits the next step is:
#   ./DEVOPS/poc1/scripts/script2_deploy-l2.sh
#   ./DEVOPS/poc1/scripts/script3_generate-drone-accounts.sh --swarm both
#   ./DEVOPS/poc1/scripts/script4_register-missions.sh
# then submit telemetry per drone. See README for the full sequence.
# =============================================================================

# -e (errexit) exit on any error
# -u (nounset) error on undefined variables
# -o pipefail  a pipe fails if any stage fails
set -euo pipefail

# parse arguments
NO_DEBUGGER=false
while [ $# -gt 0 ]; do
    case "$1" in
        --no-debugger) NO_DEBUGGER=true; shift ;;
        -h|--help)
            sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *) echo "[up] unknown arg: $1" >&2; exit 2 ;;
    esac
done

# root directory 
REPO_ROOT="${HOST_REPO_ROOT:-$(cd "$(dirname "$0")/../../.." && pwd)}"
cd "${REPO_ROOT}"

# Helper that waits for a docker container to reach the healthy state. Polls every 3s.
wait_healthy() {
    local name="$1"
    local label="$2"
    printf "  waiting for %s healthy..." "${label}"
    until docker ps --filter "name=${name}" --filter "health=healthy" -q | grep -q .; do
        printf "."
        sleep 3
    done
    printf " ✓\n"
}

# Wait for the Besu L1 RPC (ship-a) to answer. Besu has no docker healthcheck,
# so we poll the JSON-RPC directly instead of docker health status.
wait_besu() {
    printf "  waiting for Besu ship-a RPC (localhost:8545)..."
    until curl -fs -X POST -H 'Content-Type: application/json' \
        --data '{"jsonrpc":"2.0","method":"eth_blockNumber","params":[],"id":1}' \
        "${L1_HEALTH_URL:-http://localhost:8545}" >/dev/null 2>&1; do
        printf "."
        sleep 3
    done
    printf " ✓\n"
}

# ── QBFT consensus identity + live genesis (Phase 2 + Phase 3) ────────────────
# No hardcoded anything: 6 FRESH validator node keys are minted each run by
# besu's own tool, which also emits a genesis whose extraData lists their 6
# addresses (QBFT won't form otherwise). One key per ship; ship-a's enode is the
# bootnode (injected via ${L1_BOOTNODE_ENODE} in l1.yml). A fresh SECRET funder
# then replaces the genesis alloc with ONLY itself + system contracts. All of
# this must happen BEFORE the ships' genesis block is created. Scratch under
# .tmp-l1 (wiped by teardown → regenerated every run).
NODE_IMG="ghcr.io/foundry-rs/foundry:latest"
BESU_IMG="hyperledger/besu:26.7.1"

# fresh SECRET genesis funder (not the well-known anvil[1])
FAUCET_KEYVOL="convoy-faucet-key"
FAUCET_ADDR=$(MSYS_NO_PATHCONV=1 docker run --rm --user 0:0 -v "${FAUCET_KEYVOL}:/key" --entrypoint sh "${NODE_IMG}" \
  -c '[ -s /key/pk ] || cast wallet new --json 2>/dev/null | grep -oE "private_key...0x[0-9a-fA-F]{64}" | grep -oE "0x[0-9a-fA-F]{64}" | head -n1 > /key/pk; cast wallet address --private-key "$(cat /key/pk)"' | tr -d '[:space:]')

# fresh validator keys + genesis (extraData) via besu's operator tool.
# Output → a NAMED VOLUME (not a host bind mount): the Docker Desktop host-mount
# cache lags on a delete-then-recreate of the same path and trips besu's
# "--to must not exist" check. The volume is recreated fresh each run, so --to
# (/work/qbft) is always genuinely absent. Keys + genesis are read back out via
# throwaway containers.
# unique volume per run: docker volume create is a NO-OP on an existing volume,
# so reusing a name can leave a stale /work/qbft that trips besu's "--to must
# not exist" check. A fresh unique name can never collide; sweep old ones too.
for v in $(docker volume ls -q --filter name=convoy-qbft-out); do docker volume rm "$v" >/dev/null 2>&1 || true; done
QBFT_VOL="convoy-qbft-out-$(date +%s%N)"
docker volume create "${QBFT_VOL}" >/dev/null
# Run besu via `sh -c`, NOT the image's default entrypoint: the besu docker
# entrypoint wrapper pre-creates the --to directory, so generate-blockchain-config
# then sees it existing → "Output directory already exists". Bypassing the wrapper
# lets besu create --to itself.
MSYS_NO_PATHCONV=1 docker run --rm --user 0:0 --entrypoint sh \
  -v "${REPO_ROOT}/LAYER1/poc1/besu-l1/qbftConfigFile.json:/qbft/qbftConfigFile.json:ro" \
  -v "${QBFT_VOL}:/work" "${BESU_IMG}" \
  -c 'besu operator generate-blockchain-config --config-file=/qbft/qbftConfigFile.json --to=/work/qbft' >/dev/null
# one fresh key per ship (sorted validator-address order = stable a..f); ship-a = bootnode
ADDRS=$(MSYS_NO_PATHCONV=1 docker run --rm -v "${QBFT_VOL}:/work" --entrypoint sh "${NODE_IMG}" -c 'ls /work/qbft/keys' | tr -d '\r' | sort)
i=0; BOOTNODE_PUBKEY=""
for addr in ${ADDRS}; do
    ship=$(echo "a b c d e f" | cut -d' ' -f$((i+1)))
    MSYS_NO_PATHCONV=1 docker run --rm --user 0:0 -v "${QBFT_VOL}:/work" -v "convoy-ship-${ship}-node:/nodekey" --entrypoint sh "${NODE_IMG}" -c "cat /work/qbft/keys/${addr}/key.priv > /nodekey/key.priv"
    [ "${ship}" = "a" ] && BOOTNODE_PUBKEY=$(MSYS_NO_PATHCONV=1 docker run --rm -v "${QBFT_VOL}:/work" --entrypoint sh "${NODE_IMG}" -c "cat /work/qbft/keys/${addr}/key.pub" | tr -d '[:space:]')
    i=$((i+1))
done
export L1_BOOTNODE_ENODE="enode://$(printf '%s' "${BOOTNODE_PUBKEY}" | sed 's/^0x//')@172.28.0.11:30303"
echo "  seeded 6 fresh QBFT validator keys; bootnode ship-a enode exported"

# live genesis = besu operator's (fresh extraData) with alloc stripped to funder-only
mkdir -p "${REPO_ROOT}/SIMULATOR/poc1/demo/.tmp-l1"
MSYS_NO_PATHCONV=1 docker run --rm -v "${QBFT_VOL}:/work" --entrypoint sh "${NODE_IMG}" -c 'cat /work/qbft/genesis.json' > "${REPO_ROOT}/SIMULATOR/poc1/demo/.tmp-l1/genesis.operator.json"
python3 - "$FAUCET_ADDR" "${REPO_ROOT}/SIMULATOR/poc1/demo/.tmp-l1/genesis.operator.json" "${REPO_ROOT}/SIMULATOR/poc1/demo/.tmp-l1/genesis.json" <<'PY'
import json, sys
funder, tmpl, out = sys.argv[1], sys.argv[2], sys.argv[3]
g = json.load(open(tmpl))
g["alloc"] = {k: v for k, v in g["alloc"].items() if "code" in v}   # keep system contracts (EIP-4788), drop known-key EOAs
g["alloc"][funder] = {"balance": "1000000000000000000000000"}
json.dump(g, open(out, "w"), indent=2)
PY
echo "  minted fresh secret genesis funder ${FAUCET_ADDR}; live genesis (fresh validators + funder-only alloc)"

echo "  [1/4] L1 chain — 6 Besu QBFT validators (ships A–F)"
echo "═══════════════════════════════════════════════════════════════"
docker volume create convoy-l1-deployments >/dev/null   # shared L1 deploy record — must exist before any compose that declares it external
docker volume create convoy-l2-deployments >/dev/null   # shared L2 deploy record (fresh devnet deployer #1) — Phase 4 Stage 2
docker compose --project-directory . -f LAYER1/poc1/docker-compose.l1.yml up -d 2>&1 | tail -3
wait_besu

echo
echo "═══════════════════════════════════════════════════════════════"
echo "  [2/4] L1 contracts — Registry, Verifier, CommandLog"
echo "═══════════════════════════════════════════════════════════════"

# If contracts at the addresses expected by local.env already have code,
# skip the deploy. Otherwise a re-run with old chain state would deploy
# fresh contracts at SHIFTED addresses (deployer nonce drift), and every
# downstream script reading local.env would point at the wrong contracts.
. LAYER1/poc1/deployments/local.env

# ── Owner key custody: import anvil[0] into ship A's volume (L1 command node) ──
# The owner/deployer key deploys + owns the L1 contracts. It lives ONLY in ship
# A's volume; deploy-l1, deploy-stark-verifier and the cast calls below all read
# it from there — it's never passed as --private-key on the host command line.
FOUNDRY_IMG="ghcr.io/foundry-rs/foundry:latest"
OWNER_KEYVOL="convoy-devops-key"
ensure_ship_key() {   # $1 = key volume   $2 = raw private key
    MSYS_NO_PATHCONV=1 docker run --rm -v "$1:/key" --entrypoint sh "${FOUNDRY_IMG}" -c 'test -s /key/pk' 2>/dev/null && return 0
    echo "  importing owner key into ship volume $1 (host never keeps it)"
    printf "%s" "$2" | MSYS_NO_PATHCONV=1 docker run --rm -i --user 0:0 -v "$1:/key" --entrypoint sh "${FOUNDRY_IMG}" -c 'cat > /key/pk'
}

ensure_ship_file() {   # $1 = key volume   $2 = filename under /key   $3 = raw value
    MSYS_NO_PATHCONV=1 docker run --rm -v "$1:/key" --entrypoint sh "${FOUNDRY_IMG}" -c "test -s /key/$2" 2>/dev/null && return 0
    echo "  importing $2 into ship volume $1 (host never keeps it)"
    printf "%s" "$3" | MSYS_NO_PATHCONV=1 docker run --rm -i --user 0:0 -v "$1:/key" --entrypoint sh "${FOUNDRY_IMG}" -c "cat > /key/$2"
}

# Mint a FRESH secp256k1 signer straight into a ship volume (born in-container;
# host + repo never hold the key). Idempotent: reuses an existing key so a
# mid-mission re-run doesn't rotate a registered identity — a NEW mission = a
# clean-slate down that wipes these volumes. Echoes the derived 0x… address.
mint_ship_key() {   # $1 = key volume   $2 = filename under /key (default: pk) ; echoes derived 0x… address
    local f="${2:-pk}"
    MSYS_NO_PATHCONV=1 docker run --rm --user 0:0 -v "$1:/key" --entrypoint sh "${FOUNDRY_IMG}" \
      -c '[ -s "/key/$1" ] || cast wallet new --json 2>/dev/null | grep -oE "private_key...0x[0-9a-fA-F]{64}" | grep -oE "0x[0-9a-fA-F]{64}" | head -n1 > "/key/$1"; cast wallet address --private-key "$(cat /key/$1)"' \
      _ "$f" | tr -d '[:space:]'
}
copy_ship_key() {   # $1 src vol  $2 src file  $3 dst vol  $4 dst file  (key stays in container-land)
    MSYS_NO_PATHCONV=1 docker run --rm --user 0:0 -v "$1:/src:ro" -v "$3:/dst" --entrypoint sh "${FOUNDRY_IMG}" \
        -c "[ -s /dst/$4 ] || cp /src/$2 /dst/$4"
}

# B2: the L1 contract deployer is now a FRESH SECRET key, minted in-container
# (host/repo never see it) — not the well-known anvil[0]. Its address is
# unpredictable, so Registry/Verifier/CommandLog + the GPS suite land at DYNAMIC
# addresses, carried entirely by the deploy record. Funded below (gas is free but
# forge broadcast wants a funded sender); stays nonce-0 until deploy-l1.
DEPLOYER_ADDR=$(mint_ship_key "${OWNER_KEYVOL}")

# Genesis funder: minted fresh + secret above (Phase 2), pre-funded in the templated
# live genesis — no longer the well-known anvil[1]. FAUCET_KEYVOL is set above.

# Relay + commander signers: FRESH per mission, born inside each ship's volume
# (no hardcoded key; host/repo never see it). Their derived addresses are
# registered on-chain by DeployL1 (exported below → the deploy-l1 service).
# Free gas (zeroBaseFee + --min-gas-price=0) → fresh keys need no funding.
#
# alpha relay = ONE identity, two homes: ship F's evm_pk (the ship-side submitter
# signs L1 with it) + convoy-relay-alpha-key (the bootstrapper's core deploy).
ALPHA_RELAY_ADDR=$(mint_ship_key "convoy-ship-f-key" "evm_pk")
copy_ship_key "convoy-ship-f-key" "evm_pk" "convoy-relay-alpha-key" "pk"
BRAVO_RELAY_ADDR=$(mint_ship_key "convoy-ship-b-key" "evm_pk")
copy_ship_key "convoy-ship-b-key" "evm_pk" "convoy-relay-bravo-key" "pk"
# commander (ship D): signs Registry.deploy + mission orders (script4) + the advance finale
COMMANDER_ADDR=$(mint_ship_key "convoy-ship-d-key")
MISSION_OWNER_ADDR=$(mint_ship_key "convoy-owner-key")
export ALPHA_RELAY_ADDR BRAVO_RELAY_ADDR COMMANDER_ADDR MISSION_OWNER_ADDR
echo "  minted fresh mission keys (host never saw them):"
echo "    alpha relay=${ALPHA_RELAY_ADDR}  bravo relay=${BRAVO_RELAY_ADDR}  commander=${COMMANDER_ADDR}"

export NODES="node1 node2 node3 node4 node5 node1b node2b node3b node4b node5b shipd shipf shipb devops"

# ── TLS own Mints ──────────
echo "[factory] ensuring per-node cert volumes exist (nodes self-enroll on boot)"
for N in $NODES; do docker volume create "convoy-tls-$N" >/dev/null; done

# Fund the fresh signers from the owner (genesis-funded; the fresh addrs aren't
# in genesis alloc). Gas is free here, but bootstrapper setup-base MOVES value
# (bridge/account funding) and a zero-balance signer hangs it. Owner key never
# leaves ship A's volume; cast reads it in-container. Besu is reachable on the
# host-published RPC (same endpoint the host polls).
fund_addr() {   # $1 = recipient 0x…   $2 = label
    echo "  funding ${2} ${1} from genesis faucet…"
    MSYS_NO_PATHCONV=1 docker run --rm -v "${FAUCET_KEYVOL}:/key:ro" --entrypoint sh "${FOUNDRY_IMG}" \
        -c "cast send \"$1\" --rpc-url http://host.docker.internal:8545 --private-key \"\$(cat /key/pk)\" --value 100000ether --legacy --gas-price 0 >/dev/null"
}
fund_addr "${ALPHA_RELAY_ADDR}" "alpha relay"
fund_addr "${BRAVO_RELAY_ADDR}" "bravo relay"
fund_addr "${COMMANDER_ADDR}"  "commander"
fund_addr "${MISSION_OWNER_ADDR}" "mission owner"
fund_addr "${DEPLOYER_ADDR}" "L1 deployer"

core_has_code() {
    local a="${1:-}"; [ -z "$a" ] && return 1
    local code
    code=$(curl -s -X POST "${URL}" -H "Content-Type: application/json" \
        --data "{\"jsonrpc\":\"2.0\",\"method\":\"eth_getCode\",\"params\":[\"${a}\",\"latest\"],\"id\":1}" \
        | grep -oE '"result":"0x[0-9a-fA-F]*"' | cut -d'"' -f4)
    [ "${#code}" -gt 4 ]
}
CORE_ADDR=""

bootstrap_core() {   # $1=swarm  $2=config file   (signer read from the relay volume)
    local swarm="$1" cfg="$2"
    local keyvol="convoy-relay-${swarm}-key"
    local out="${REPO_ROOT}/LAYER1/poc1/bootstrap/output/addresses-${swarm}.json"
    CORE_ADDR=""
    [ -f "${out}" ] && CORE_ADDR=$(grep -oE '"coreContract"[^"]*"0x[0-9a-fA-F]+"' "${out}" | head -1 | grep -oE '0x[0-9a-fA-F]+' || true)
    if core_has_code "${CORE_ADDR}"; then echo "  reusing ${swarm} core ${CORE_ADDR}"; return 0; fi
    echo "  deploying ${swarm} Starknet core (bootstrapper-v2 setup-base)..."
    mkdir -p "${REPO_ROOT}/LAYER1/poc1/bootstrap/output"; printf '{}' > "${out}"
    # BASE_LAYER_PRIVATE_KEY read from the relay volume IN-CONTAINER (never on the
    # host CLI / never in ps); then re-exec the image's real entrypoint (tini).
    MSYS_NO_PATHCONV=1 docker run --rm -w /app/build-artifacts \
        -v "${keyvol}:/key" \
        -v "${REPO_ROOT}/LAYER1/poc1/bootstrap:/bootstrap" \
        --entrypoint sh \
        ghcr.io/madara-alliance/bootstrapper-v2:nightly-b185bb3 \
        -c 'export BASE_LAYER_PRIVATE_KEY=$(cat /key/pk); exec tini -- bootstrapper-v2 "$@"' sh \
        setup-base --config-path "/bootstrap/${cfg}" \
        --addresses-output-path "/bootstrap/output/addresses-${swarm}.json" 2>&1 \
        | grep -E "Deployed|config hash|saved" | tail -14
    CORE_ADDR=$(grep -oE '"coreContract"[^"]*"0x[0-9a-fA-F]+"' "${out}" | head -1 | grep -oE '0x[0-9a-fA-F]+' || true)
}
bootstrap_core alpha config.json       ; STARKNET_CORE_ADDR_ALPHA="${CORE_ADDR}"
bootstrap_core bravo config-bravo.json ; STARKNET_CORE_ADDR_BRAVO="${CORE_ADDR}"
[ -n "${STARKNET_CORE_ADDR_ALPHA}" ] && [ -n "${STARKNET_CORE_ADDR_BRAVO}" ] || { echo "[up] bootstrapper failed" >&2; exit 1; }
export STARKNET_CORE_ADDR_ALPHA STARKNET_CORE_ADDR_BRAVO
echo "  Alpha core: ${STARKNET_CORE_ADDR_ALPHA}"
echo "  Bravo core: ${STARKNET_CORE_ADDR_BRAVO}"

already_deployed=true
for var in REGISTRY_ADDR CONVOY_VERIFIER_ADDR COMMAND_LOG_ADDR; do
    addr="${!var}"
    code=$(curl -s -X POST "${URL}" -H "Content-Type: application/json" \
        --data "{\"jsonrpc\":\"2.0\",\"method\":\"eth_getCode\",\"params\":[\"${addr}\",\"latest\"],\"id\":1}" \
        | grep -oE '"result":"0x[0-9a-fA-F]*"' | cut -d'"' -f4)
    if [ "${#code}" -le 4 ]; then
        already_deployed=false
        break
    fi
done

# Bring up just ship D's + devops's TLS edges before the deploy, so the deploy-l1 service can reach the Besu RPC through the TLS mesh.
docker compose --project-directory . -f LAYER1/poc1/docker-compose.l1.yml -f LAYER1/poc1/docker-compose.tls.yml -f DEVOPS/poc1/docker-compose.devops.yml --profile tls up -d convoy-certificate-authority convoy-tls-shipd convoy-tls-devops

# Self-enrolling sidecars need a few seconds to keygen + fetch-cert + start stunnel
# (the old pre-sealed-cert model had certs ready instantly). Wait for the
# devops->shipd mTLS tunnel to actually answer before any step that uses it.
echo "  waiting for devops->shipd mTLS tunnel (convoy-tls-devops:18545)"
tunnel_ready=false
for i in $(seq 1 60); do
    if MSYS_NO_PATHCONV=1 docker run --rm --network convoy-l1 --entrypoint cast "${FOUNDRY_IMG}" \
         block-number --rpc-url http://convoy-tls-devops:18545 >/dev/null 2>&1; then
        echo "  ✓ mTLS tunnel ready"; tunnel_ready=true; break
    fi
    printf '.'; sleep 2
done
${tunnel_ready} || { echo "  ✗ mTLS tunnel not ready after 120s"; exit 1; }

docker compose --project-directory . -f DEVOPS/poc1/docker-compose.devops.yml --profile deploy up -d deploy-l1 >/dev/null
# The deploy record lands in the root-owned convoy-l1-deployments volume, but the
# foundry image runs deploy-l1.sh as a non-root user → make /deploy writable to it.
MSYS_NO_PATHCONV=1 docker exec -u 0 convoy-deploy-l1 chmod 0777 /deploy 2>/dev/null || true
if ${already_deployed}; then
    echo "  L1 contracts already deployed at the local.env addresses — skipping."
    echo "    Registry:         ${REGISTRY_ADDR}"
    echo "    Verifier:         ${CONVOY_VERIFIER_ADDR}"
    echo "    CommandLog:       ${COMMAND_LOG_ADDR}"
else
    MSYS_NO_PATHCONV=1 docker exec \
        -e L1_RPC="http://ship-d:8545" \
        -e COMMANDER_ADDR="${COMMANDER_ADDR}" \
        -e ALPHA_RELAY_ADDR="${ALPHA_RELAY_ADDR}" \
        -e BRAVO_RELAY_ADDR="${BRAVO_RELAY_ADDR}" \
        -e STARK_VERIFIER_ADDR="0x959922be3caee4b8cd9a407cc3ac1c251c2007b1" \
        -e STARKNET_CORE_ADDR_ALPHA="${STARKNET_CORE_ADDR_ALPHA}" \
        -e STARKNET_CORE_ADDR_BRAVO="${STARKNET_CORE_ADDR_BRAVO}" \
        -e CONVOY_SPEED="100" \
        -e MISSION_OWNER_ADDR="${MISSION_OWNER_ADDR}" \
        convoy-deploy-l1 sh /node/deploy-l1.sh 2>&1 \
        | grep -E "deployed at|deploy-l1\]" | head -20
fi

# B2: the deployer is fresh → Registry/Verifier/CommandLog are at DYNAMIC addresses.
# Load the real ones from the deploy record (written by deploy-l1.sh) so the GPS
# wiring + ownership handoff below target the contracts that actually exist, not
# the stale local.env literals.
eval "$(MSYS_NO_PATHCONV=1 docker run --rm -v convoy-l1-deployments:/deploy:ro --entrypoint cat "${FOUNDRY_IMG}" /deploy/addresses.env)"

# ── [2b] StarkWare 2023_9 GPS verifier suite + wire the convoy Verifier to it ──
echo "  [2b] StarkWare 2023_9 GPS verifier suite (byte-identical mainnet bytecode)"
STARK_ENV="${REPO_ROOT}/SIMULATOR/poc1/demo/.tmp-l1/stark-verifier.env"
GPS_ADDR=""
[ -f "${STARK_ENV}" ] && GPS_ADDR=$(grep '^GPS_STATEMENT_VERIFIER_ADDR=' "${STARK_ENV}" | cut -d= -f2)
if core_has_code "${GPS_ADDR}"; then
    echo "  reusing STARK verifier suite (GPS ${GPS_ADDR})"
else
    "${REPO_ROOT}/DEVOPS/poc1/scripts/deploy-stark-verifier.sh"
    GPS_ADDR=$(grep '^GPS_STATEMENT_VERIFIER_ADDR=' "${STARK_ENV}" | cut -d= -f2)
fi
echo "  wiring convoy Verifier ${CONVOY_VERIFIER_ADDR} -> GPS ${GPS_ADDR}"
MSYS_NO_PATHCONV=1 docker run --rm --network convoy-l1 -v "${OWNER_KEYVOL}:/key" --entrypoint sh "${FOUNDRY_IMG}" \
    -c 'PK=$(cat /key/pk); exec cast "$@" --private-key "$PK"' sh \
    send "${CONVOY_VERIFIER_ADDR}" "setStarkVerifier(address)" "${GPS_ADDR}" \
    --rpc-url http://convoy-tls-devops:18545 \
    --legacy --gas-price 0 >/dev/null 2>&1 && echo "  ✓ starkVerifier wired"

# ── Fold the GPS verifier-suite addresses into the deploy record so the provers +
#    ship-side submitters read them dynamically. Needed once the L1 deployer goes
#    fresh (Step B): the GPS addresses stop being canonical and the baked compose
#    env would be wrong. Appended here because the suite is deployed in [2b], after
#    deploy-l1.sh wrote the first half of the record.
MSYS_NO_PATHCONV=1 docker exec -i convoy-deploy-l1 sh -c 'cat >> /deploy/addresses.env' <<EOF
export GPS_STATEMENT_VERIFIER_ADDR=$(grep '^GPS_STATEMENT_VERIFIER_ADDR=' "${STARK_ENV}" | cut -d= -f2)
export MERKLE_STATEMENT_CONTRACT_ADDR=$(grep '^MERKLE_STATEMENT_CONTRACT_ADDR=' "${STARK_ENV}" | cut -d= -f2)
export FRI_STATEMENT_CONTRACT_ADDR=$(grep '^FRI_STATEMENT_CONTRACT_ADDR=' "${STARK_ENV}" | cut -d= -f2)
export MEMORY_PAGE_FACT_REGISTRY_ADDR=$(grep '^MEMORY_PAGE_FACT_REGISTRY_ADDR=' "${STARK_ENV}" | cut -d= -f2)
EOF
echo "  ✓ GPS suite addresses folded into deploy record"

# ── Hand L1 contract ownership to the fresh secret mission owner. Runs AFTER the
#    GPS deploy so the deployer's nonce through GPS stays canonical; the deployer
#    now owns nothing it controls. set-mission-config (step 4) signs as this owner.
echo "  handing L1 ownership → mission owner ${MISSION_OWNER_ADDR}"
MSYS_NO_PATHCONV=1 docker run --rm --network convoy-l1 -v "${OWNER_KEYVOL}:/key" --entrypoint sh "${FOUNDRY_IMG}" \
    -c 'PK=$(cat /key/pk); exec cast "$@" --private-key "$PK"' sh \
    send "${REGISTRY_ADDR}" "transferOwnership(address)" "${MISSION_OWNER_ADDR}" \
    --rpc-url http://convoy-tls-devops:18545 \
    --legacy --gas-price 0 >/dev/null 2>&1 && echo "  ✓ Registry owner → mission owner"
MSYS_NO_PATHCONV=1 docker run --rm --network convoy-l1 -v "${OWNER_KEYVOL}:/key" --entrypoint sh "${FOUNDRY_IMG}" \
    -c 'PK=$(cat /key/pk); exec cast "$@" --private-key "$PK"' sh \
    send "${CONVOY_VERIFIER_ADDR}" "transferOwnership(address)" "${MISSION_OWNER_ADDR}" \
    --rpc-url http://convoy-tls-devops:18545 \
    --legacy --gas-price 0 >/dev/null 2>&1 && echo "  ✓ Verifier owner → mission owner"

echo 

echo 
echo "═══════════════════════════════════════════════════════════════"
echo "  [3/4] L2 stack — 10 Madara + 2 pathfinder leaders + prover APIs"
echo "═══════════════════════════════════════════════════════════════"
# ── [3a] Seed alpha's and bravo's genesis (--devnet) so the --sequencer runtime has the
#         10 predeployed accounts.
seed_sequencer() {   # $1 = alpha | bravo
    local s="$1"
    docker ps --format '{{.Names}}' | grep -q "^convoy-madara-${s}$" && return 0
    echo "  seeding ${s} genesis (--devnet one-shot)..."
    docker compose --project-directory . -f LAYER1/poc1/docker-compose.l1.yml -f LAYER2/poc1/docker-compose.l2.yml --profile seed up -d "madara-${s}-seed"
    local tries=0
    until docker logs "convoy-madara-${s}-seed" 2>&1 | grep -q "computed for #0"; do
        tries=$((tries+1)); [ "$tries" -gt 60 ] && { echo "  ${s} seed TIMEOUT"; docker logs "convoy-madara-${s}-seed" 2>&1 | tail -5; break; }
        sleep 1
    done
    sleep 4
    # Phase 4 Stage 2: capture the fresh devnet deployer (#1) addr+key from this
    # seed's startup print → shared L2 record (same value on both swarms).
    local blk a1 pk1
    blk=$(docker logs "convoy-madara-${s}-seed" 2>&1 | grep -A1 '(#1) Address:')
    a1=$(printf '%s\n' "$blk" | grep -oE '0x[0-9a-fA-F]+' | sed -n 1p)
    pk1=$(printf '%s\n' "$blk" | grep -oE '0x[0-9a-fA-F]+' | sed -n 2p)
    if [ -n "$a1" ] && [ -n "$pk1" ]; then
        printf 'export L2_DEPLOYER_ADDR=%s\nexport L2_DEPLOYER_PK=%s\n' "$a1" "$pk1" | \
          MSYS_NO_PATHCONV=1 docker run --rm -i --user 0:0 -v convoy-l2-deployments:/l2deploy --entrypoint sh "${NODE_IMG}" -c 'cat > /l2deploy/deployer.env'
        echo "  ${s} devnet deployer #1 → L2 record (${a1})"
    else
        echo "  WARNING: could not capture devnet #1 from ${s} seed log"
    fi
    docker compose --project-directory . -f LAYER1/poc1/docker-compose.l1.yml -f LAYER2/poc1/docker-compose.l2.yml --profile seed rm -sf "madara-${s}-seed"
    echo "  ${s} genesis seeded ✓"
}
# Phase 4 Stage 2: fresh per-run Madara devnet seed → unique L2 deployer (#1).
# One seed shared by BOTH swarms → identical #1 addr+key (single-deployer model).
# 248-bit random, safely < STARK prime; seed one-shots read it via compose env.
export MADARA_DEVNET_SEED="0x$(openssl rand -hex 31)"
echo "  minted fresh per-run Madara devnet seed (L2 deployer #1 unique this run)"
seed_sequencer alpha
seed_sequencer bravo

# ── Wave 1: sequencers FIRST (avoid the thundering-herd healthcheck race) ──
# Launching the whole L2 stack at once starves the sequencers' /health for a
# moment, and compose aborts the entire `up` on the first transient "unhealthy"
# reading. So bring the two sequencers up ALONE and poll them healthy first
# (wait_healthy never aborts); by the time the full up runs they're warm and
# answer /health instantly, so the gate passes cleanly.
docker compose --project-directory . -f LAYER1/poc1/docker-compose.l1.yml -f LAYER2/poc1/docker-compose.l2.yml --profile l2 up -d madara-alpha madara-bravo 2>&1 | tail -3
wait_healthy "convoy-madara-alpha" "madara-alpha (sequencer)"
wait_healthy "convoy-madara-bravo" "madara-bravo (sequencer)"

# ── Wave 2: the rest of the L2 stack + the full TLS mesh ──────────────────
mkdir -p "${REPO_ROOT}/SIMULATOR/poc1/demo/.tmp-l2"   # drones read the factory-published convoy_protocol address from here (ro mount)
docker compose --project-directory . -f LAYER1/poc1/docker-compose.l1.yml -f LAYER1/poc1/docker-compose.tls.yml -f LAYER2/poc1/docker-compose.l2.yml -f LAYER2/poc1/docker-compose.tls.yml -f PROOF/poc1/docker-compose.tls.yml --profile l2 --profile tls up -d 2>&1 | tail -3

wait_healthy "convoy-pathfinder-alpha-1" "pathfinder-alpha-1 (leader archive)"
wait_healthy "convoy-pathfinder-bravo-1" "pathfinder-bravo-1 (leader archive)"

if ! ${NO_DEBUGGER}; then
    echo
    echo "═══════════════════════════════════════════════════════════════"
    echo "  [4/4] Dozzle log viewer"
    echo "═══════════════════════════════════════════════════════════════"
    docker compose -f SIMULATOR/debugger/docker-compose.yml up -d 2>&1 | tail -3
    echo "  → http://localhost:8888  (sidebar grouped by drone hardware)"
fi

echo
echo "═══════════════════════════════════════════════════════════════"
echo "  Stack is up. Suggested next steps:"
echo "═══════════════════════════════════════════════════════════════"
echo "    ./DEVOPS/poc1/scripts/script2_deploy-l2.sh --swarm both"
echo "    ./DEVOPS/poc1/scripts/script3_generate-drone-accounts.sh --swarm both"
echo "    ./DEVOPS/poc1/scripts/script4_register-missions.sh --swarm both"
echo "    # after step 4, the drones submit AUTONOMOUSLY — each"
echo "    #   convoy-machine-<swarm>-<id> watches its own L2 node for the"
echo "    #   mission to open and submits its own telemetry (no manual step)."
echo "    

docker run --rm --network convoy-l1 ghcr.io/foundry-rs/foundry:latest \
  -c "cast call 0x9fE46736679d2D9a65F0992F2272dE9f3c7fa6e0 'advanceCount()(uint256)' --rpc-url http://convoy-tls-devops:18545"   
  
"
echo "    

docker run --rm --network convoy-l1 -v convoy-ship-d-key:/key --entrypoint sh ghcr.io/foundry-rs/foundry:latest -c "\
  cast send 0x9fE46736679d2D9a65F0992F2272dE9f3c7fa6e0 \
    'advance(uint256,uint256,uint256)' 1 2 100 \
    --rpc-url http://convoy-tls-devops:18545 \
    --private-key '$(cat /key/pk)' \
    --legacy"  
    
"
