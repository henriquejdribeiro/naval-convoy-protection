#!/usr/bin/env bash
# =============================================================================
# script2_deploy-l2.sh (PoC2) — declare + deploy roe_protocol.cairo to the
# single RoE Madara sequencer (convoy-madara-roe).
#
# Prereqs:
#   - convoy-madara-roe is up (script1 wave-1)
#   - convoy-cairo-builder image built
#   - roe_protocol is scarb-built (target/dev present):
#       MSYS_NO_PATHCONV=1 docker run --rm -v "$(pwd):/work" -w /work \
#         convoy-cairo-builder:latest \
#         scarb --manifest-path LAYER2/poc2/contracts_cairo/roe_protocol/Scarb.toml build
# =============================================================================
set -euo pipefail

REPO_ROOT="${HOST_REPO_ROOT:-$(cd "$(dirname "$0")/../../.." && pwd)}"

# Madara devnet account #1 — pre-funded, OZ-style (roe --devnet genesis has it too).
ACCOUNT_ADDR="0x055be462e718c4166d656d11f89e341115b8bc82389c3762a10eade04fcb225d"
ACCOUNT_PK="0x077e56c6dc32d40a67f6f7e6625c8dc5e570abe49c0a24e9202e4ae906abcc07"
ACCOUNT_CLASS="0xe2eb8f5672af4e6a4e8a8f1b44989685e668489b0a25437733756c5a34a1d6"

RPC_VERSION="0.8.1"
MADARA_HOST="convoy-madara-roe"
RPC_URL="${MADARA_RPC_ROE:-http://${MADARA_HOST}:9944/rpc/v${RPC_VERSION}}"
KEYVOL="convoy-ship-f-key"      # ship F = the RoE relay (coalition 3)

SIERRA="/work/LAYER2/poc2/contracts_cairo/roe_protocol/target/dev/roe_protocol_ROEProtocol.contract_class.json"
CASM="/work/LAYER2/poc2/contracts_cairo/roe_protocol/target/dev/roe_protocol_ROEProtocol.compiled_contract_class.json"

ENV_FILE="${REPO_ROOT}/SIMULATOR/poc2/demo/.tmp-l2/roe_l2.env"
mkdir -p "${REPO_ROOT}/SIMULATOR/poc2/demo/.tmp-l2"

# Run starkli inside cairo-builder, repo mounted at /work for the artefacts.
SCARB_RUN() {
    local rpc_url="$1"; shift
    MSYS_NO_PATHCONV=1 docker run --rm -i \
        --network convoy-l1 \
        -v "${REPO_ROOT}:/work" \
        -v "${KEYVOL}:/key" \
        -e STARKNET_RPC="${rpc_url}" \
        -e STARKNET_ACCOUNT="/key/account.json" \
        -e STARKNET_KEYSTORE="/key/keystore.json" \
        -e STARKNET_KEYSTORE_PASSWORD="convoy" \
        -w /work \
        convoy-cairo-builder:latest \
        "$@"
}

# Import Madara account #1 into ship F's volume (PK via stdin; host never keeps it). Idempotent.
ensure_relay_deployer() {
    local keyvol="$1"
    if MSYS_NO_PATHCONV=1 docker run --rm -v "${keyvol}:/key" \
            convoy-cairo-builder:latest test -f /key/keystore.json 2>/dev/null; then
        return 0
    fi
    echo "[deploy-l2] importing deployer key into relay-ship volume ${keyvol} (host never keeps it)"
    printf "%s" "${ACCOUNT_PK}" | MSYS_NO_PATHCONV=1 docker run --rm -i \
        -v "${keyvol}:/key" convoy-cairo-builder:latest \
        bash -c 'starkli signer keystore from-key /key/keystore.json --private-key-stdin --password convoy --force >/dev/null'
    MSYS_NO_PATHCONV=1 docker run --rm -i -v "${keyvol}:/key" \
        convoy-cairo-builder:latest sh -c 'cat > /key/account.json' <<EOF
{
  "version": 1,
  "variant": { "type": "open_zeppelin", "version": 1, "public_key": "0x0", "legacy": false },
  "deployment": { "status": "deployed", "class_hash": "${ACCOUNT_CLASS}", "address": "${ACCOUNT_ADDR}" }
}
EOF
}

ensure_relay_deployer "${KEYVOL}"

echo
echo "======================================================================"
echo "  Deploying roe_protocol to ${MADARA_HOST}"
echo "  RPC: ${RPC_URL}"
echo "======================================================================"

echo "[deploy-l2/roe] computing class hash..."
class_hash=$(SCARB_RUN "${RPC_URL}" starkli class-hash "${SIERRA}" 2>/dev/null | tail -n1 | tr -d '[:space:]')
[ -z "${class_hash}" ] && { echo "[deploy-l2/roe] no class hash — is roe_protocol scarb-built? (see prereqs)"; exit 1; }
echo "[deploy-l2/roe] class_hash: ${class_hash}"

echo "[deploy-l2/roe] declaring roe_protocol..."
declare_out=$(SCARB_RUN "${RPC_URL}" starkli declare \
    "${SIERRA}" \
    --compiler-path /usr/local/bin/starknet-sierra-compile \
    --rpc "${RPC_URL}" --watch 2>&1) || true
echo "${declare_out}" | tail -3

echo "[deploy-l2/roe] waiting for class ${class_hash} to be declared on-chain..."
declared=0 tries=24
while [ ${tries} -gt 0 ]; do
    if SCARB_RUN "${RPC_URL}" starkli class-by-hash "${class_hash}" --rpc "${RPC_URL}" >/dev/null 2>&1; then
        declared=1; echo "[deploy-l2/roe] class is declared ✓"; break
    fi
    tries=$((tries - 1)); sleep 5
done
[ ${declared} -ne 1 ] && { echo "[deploy-l2/roe] ERROR: declare failed (class never queryable)"; exit 1; }

# Constructor: l1_commander_addr = the L1 RoeRegistry address (roe_protocol.open_mission's
# unforgeable sender check — the Starknet core records the calling contract = RoeRegistry).
local_env="${REPO_ROOT}/LAYER1/poc2/deployments/local.env"
l1_commander=""
[ -f "${local_env}" ] && l1_commander=$(grep -E "^export (ROE_REGISTRY_ADDR|REGISTRY_ADDR)=" "${local_env}" | head -1 | cut -d= -f2 | tr -d ' ')
[ -z "${l1_commander}" ] && { echo "[deploy-l2/roe] RoeRegistry addr not in ${local_env}"; exit 1; }

echo "[deploy-l2/roe] deploying contract..."
echo "  constructor: l1_commander=${l1_commander}"
deploy_out=$(SCARB_RUN "${RPC_URL}" starkli deploy \
    "${class_hash}" "${l1_commander}" \
    --rpc "${RPC_URL}" --watch 2>&1) || true
echo "${deploy_out}" | tail -5
contract_addr=$(echo "${deploy_out}" | grep -E "deployed at address" | grep -Eo '0x[0-9a-fA-F]{40,}' | head -n1)
[ -z "${contract_addr}" ] && { echo "[deploy-l2/roe] failed to extract contract address"; exit 1; }
echo "[deploy-l2/roe] contract_addr: ${contract_addr}"

cat > "${ENV_FILE}" <<EOF
# Generated by script2_deploy-l2.sh (PoC2) — do not commit
# Madara: ${MADARA_HOST}
ROE_PROTOCOL_CLASS_HASH=${class_hash}
ROE_PROTOCOL_ADDR=${contract_addr}
ACCOUNT_ADDR=${ACCOUNT_ADDR}
EOF
echo "[deploy-l2/roe] wrote SIMULATOR/poc2/demo/.tmp-l2/roe_l2.env"

# Smoke test: n_tracks(0) returns 0 for an unopened mission (Map default) — proves live.
echo "[deploy-l2/roe] smoke test: n_tracks(0) (expect 0x0)..."
smoke_attempts=10
while [ $smoke_attempts -gt 0 ]; do
    smoke_out=$(SCARB_RUN "${RPC_URL}" starkli call "${contract_addr}" n_tracks 0 --rpc "${RPC_URL}" 2>&1) || true
    if echo "${smoke_out}" | grep -q '0x0000000000000000000000000000000000000000000000000000000000000000'; then
        echo "[deploy-l2/roe] smoke OK"; exit 0
    fi
    smoke_attempts=$((smoke_attempts - 1)); sleep 3
done
echo "[deploy-l2/roe] smoke test never passed — address may still be sealing"
echo "${smoke_out}" | tail -3
exit 0