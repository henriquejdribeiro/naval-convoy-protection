#!/usr/bin/env bash
# =============================================================================
# script3_generate-drone-accounts.sh (PoC2) — mint the 4 RoE node accounts
# (detector, leader, interceptor, missile) on the single RoE Madara devnet,
# deploy them via UDC, and fund them so their first signed tx isn't dropped.
#
# RoE topology (single swarm) — node_id is the on-chain index used by
# roe_protocol.submit_track/classify/engage and by RoeRegistry/RoeVerifier:
#   detector    = node 1   (reports tracks)
#   leader      = node 2   (classifies + authorises engage; a signer)
#   interceptor = node 3   (prosecutes the track; a signer)
#   missile     = node 4   (the effector; NOT a verdict signer)
# The three verdict signers are detector/leader/interceptor (missile is the
# kinetic asset, not a signer) — script4 registers those 3 pubkeys.
#
# Output per node:
#   on-chain OZ account (salt = node_id) deployed via account #1 + UDC
#   keystore.json + account.json INSIDE the node's own machine volume
#     (convoy-machine-<name>) — host never sees the private key
#   ETH + STRK balance on convoy-madara-roe
#
# Output file:
#   SIMULATOR/poc2/demo/.tmp-l2/nodes-roe.env
#     <NAME>_ID / <NAME>_ADDR / <NAME>_PUBKEY / <NAME>_KEYSTORE   (NAME upper)
#
# Prereqs:
#   - convoy-madara-roe up + healthy (script1 wave)
#   - convoy-machine-{detector,leader,interceptor,missile} running
#   - convoy-cairo-builder image built
# =============================================================================
set -euo pipefail

REPO_ROOT="${HOST_REPO_ROOT:-$(cd "$(dirname "$0")/../../.." && pwd)}"

RPC_VERSION="0.8.1"
MADARA_HOST="convoy-madara-roe"
RPC_URL="${MADARA_RPC_ROE:-http://${MADARA_HOST}:9944/rpc/v${RPC_VERSION}}"

# The deployer (account #1) + fund key live in the RoE relay ship's volume
# (ship F = coalition 3). Same volume script2 used to deploy roe_protocol.
KEYVOL="convoy-ship-f-key"

KEYSTORE_PWD="convoy"
OZ_ACCOUNT_CLASS_HASH="0xe2eb8f5672af4e6a4e8a8f1b44989685e668489b0a25437733756c5a34a1d6"

# Pre-funded Madara devnet account #1 (UDC caller — pays each node's deploy).
DEPLOYER_ADDR="0x055be462e718c4166d656d11f89e341115b8bc82389c3762a10eade04fcb225d"
DEPLOYER_PK="0x077e56c6dc32d40a67f6f7e6625c8dc5e570abe49c0a24e9202e4ae906abcc07"
DEPLOYER_CLASS="${OZ_ACCOUNT_CLASS_HASH}"

ETH_TOKEN_ADDR="0x049D36570D4e46f48e99674bd3fcc84644DdD6b96F7C741B1562B82f9e004dC7"
STRK_TOKEN_ADDR="0x04718f5a0fc34cc1af16a1cdee98ffb20c31f5cd61d6ab07201858f4287c938d"
FUND_AMOUNT_WEI="1000000000000000000"   # 1 ETH + 1 STRK per node

# RoE nodes: "name:node_id". Order = node_id order (matters for script4).
NODES=( "detector:1" "leader:2" "interceptor:3" "missile:4" )

ENV_FILE="${REPO_ROOT}/SIMULATOR/poc2/demo/.tmp-l2/nodes-roe.env"
mkdir -p "${REPO_ROOT}/SIMULATOR/poc2/demo/.tmp-l2"

LAST_USED_NONCE_HEX=""

# ── starkli in cairo-builder. Empty rpc => local crypto only. ────────────────
SK() {
    local rpc="$1"; shift
    local rpc_env=""
    [ -n "${rpc}" ] && rpc_env="-e STARKNET_RPC=${rpc}"
    MSYS_NO_PATHCONV=1 docker run --rm \
        --network convoy-l1 \
        -v "${REPO_ROOT}:/work" -w /work \
        -e STARKNET_KEYSTORE_PASSWORD="${KEYSTORE_PWD}" \
        ${rpc_env} \
        convoy-cairo-builder starkli "$@"
}

# Import account #1 into the relay ship's volume if absent (PK via stdin only).
ensure_relay_deployer() {
    local keyvol="$1"
    if MSYS_NO_PATHCONV=1 docker run --rm -v "${keyvol}:/key" \
            convoy-cairo-builder test -f /key/keystore.json 2>/dev/null; then
        return 0
    fi
    echo "[mint/roe] importing deployer key into relay-ship volume ${keyvol} (host never keeps it)" >&2
    printf "%s" "${DEPLOYER_PK}" | MSYS_NO_PATHCONV=1 docker run --rm -i \
        -v "${keyvol}:/key" convoy-cairo-builder \
        bash -c "starkli signer keystore from-key /key/keystore.json --private-key-stdin --password ${KEYSTORE_PWD} --force >/dev/null"
    MSYS_NO_PATHCONV=1 docker run --rm -i -v "${keyvol}:/key" \
        convoy-cairo-builder sh -c 'cat > /key/account.json' <<EOF
{
  "version": 1,
  "variant": { "type": "open_zeppelin", "version": 1, "public_key": "0x0", "legacy": false },
  "deployment": { "status": "deployed", "class_hash": "${DEPLOYER_CLASS}", "address": "${DEPLOYER_ADDR}" }
}
EOF
}

# Mint one node account. $1=name $2=node_id. Echoes "addr|pubkey|ks_rel".
mint_node_account() {
    local name="$1"
    local nid="$2"
    local MACHINE="convoy-machine-${name}"

    docker ps --format '{{.Names}}' | grep -qx "${MACHINE}" || {
        echo "[mint/${name}] machine ${MACHINE} not running" >&2; return 1; }

    echo "[mint/${name}] minting key INSIDE ${MACHINE} (host never sees it)" >&2
    local ks_rel="${MACHINE}:/key/keystore.json"
    MSYS_NO_PATHCONV=1 docker exec "${MACHINE}" \
        starkli signer keystore new --password "${KEYSTORE_PWD}" --force /key/keystore.json >/dev/null
    local pubkey
    pubkey=$(MSYS_NO_PATHCONV=1 docker exec "${MACHINE}" \
        starkli signer keystore inspect --raw --password "${KEYSTORE_PWD}" /key/keystore.json 2>/dev/null | tail -n1 | tr -d '[:space:]')
    [ -z "${pubkey}" ] && { echo "[mint/${name}] could not derive pubkey" >&2; return 1; }

    # Deploy OZ account via UDC, signed by account #1. salt = node_id so the
    # address is deterministic per node.
    local salt; salt=$(printf "0x%064x" "${nid}")
    local deploy_out
    deploy_out=$(MSYS_NO_PATHCONV=1 docker run --rm \
        --network convoy-l1 \
        -v "${KEYVOL}:/key" \
        -e STARKNET_RPC="${RPC_URL}" \
        -e STARKNET_ACCOUNT="/key/account.json" \
        -e STARKNET_KEYSTORE="/key/keystore.json" \
        -e STARKNET_KEYSTORE_PASSWORD="${KEYSTORE_PWD}" \
        convoy-cairo-builder \
        starkli deploy \
            "${OZ_ACCOUNT_CLASS_HASH}" "${pubkey}" \
            --salt "${salt}" \
            --rpc "${RPC_URL}" \
            --watch 2>&1)

    local addr
    addr=$(echo "${deploy_out}" | grep -E "will be deployed at address" | grep -Eo '0x[0-9a-fA-F]+' | head -n1)
    if [ -z "${addr}" ]; then
        { echo; echo "[mint/${name}] failed to extract address. Raw deploy output:"; echo "${deploy_out}"; } >&2
        return 1
    fi

    # Poll class-hash-at until the account has code (--watch can return early).
    local poll_attempts=20 poll_ok=0 on_chain
    while [ ${poll_attempts} -gt 0 ]; do
        on_chain=$(MSYS_NO_PATHCONV=1 docker run --rm \
            --network convoy-l1 \
            -e STARKNET_RPC="${RPC_URL}" \
            convoy-cairo-builder \
            starkli class-hash-at "${addr}" 2>&1 | tail -n1 | tr -d '[:space:]')
        if [ "${on_chain}" = "${OZ_ACCOUNT_CLASS_HASH}" ] || [ "${on_chain}" = "0x00${OZ_ACCOUNT_CLASS_HASH#0x}" ]; then
            poll_ok=1; break
        fi
        poll_attempts=$((poll_attempts - 1)); sleep 3
    done
    [ ${poll_ok} -eq 0 ] && { echo "[mint/${name}] deploy never sealed at ${addr}" >&2; return 1; }

    # Write account.json into the node's own volume.
    MSYS_NO_PATHCONV=1 docker exec -i "${MACHINE}" sh -c 'cat > /key/account.json' <<EOF
{
  "version": 1,
  "variant": { "type": "open_zeppelin", "version": 1, "public_key": "${pubkey}", "legacy": false },
  "deployment": { "status": "deployed", "class_hash": "${OZ_ACCOUNT_CLASS_HASH}", "address": "${addr}" }
}
EOF

    echo "${addr}|${pubkey}|${ks_rel}"
}

# Fetch the deployer's current nonce as a hex string.
deployer_nonce_hex() {
    MSYS_NO_PATHCONV=1 docker run --rm --network convoy-l1 \
        curlimages/curl:latest \
        -s -X POST "${RPC_URL}" \
        -H "Content-Type: application/json" \
        --data "{\"jsonrpc\":\"2.0\",\"method\":\"starknet_getNonce\",\"params\":[\"latest\",\"${DEPLOYER_ADDR}\"],\"id\":1}" 2>/dev/null \
        | grep -oE '"result":"0x[0-9a-fA-F]+"' | cut -d'"' -f4
}

# Fund a node with STRK + ETH (explicit nonce polling to avoid the race).
fund_node() {
    local node_addr="$1"
    local token label out rc nonce attempts
    for token in "${STRK_TOKEN_ADDR}" "${ETH_TOKEN_ADDR}"; do
        [ "${token}" = "${STRK_TOKEN_ADDR}" ] && label=STRK || label=ETH
        attempts=20
        while [ ${attempts} -gt 0 ]; do
            nonce=$(deployer_nonce_hex)
            if [ -n "${nonce}" ] && [ "${nonce}" != "${LAST_USED_NONCE_HEX}" ]; then break; fi
            attempts=$((attempts - 1)); sleep 1
        done
        [ -z "${nonce}" ] && { echo "[fund/roe] could not fetch deployer nonce" >&2; return 1; }

        out=$(MSYS_NO_PATHCONV=1 docker run --rm \
            --network convoy-l1 \
            -v "${KEYVOL}:/key" \
            -e STARKNET_RPC="${RPC_URL}" \
            -e STARKNET_ACCOUNT="/key/account.json" \
            -e STARKNET_KEYSTORE="/key/keystore.json" \
            -e STARKNET_KEYSTORE_PASSWORD="${KEYSTORE_PWD}" \
            convoy-cairo-builder \
            starkli invoke "${token}" transfer "${node_addr}" "${FUND_AMOUNT_WEI}" 0 \
                --rpc "${RPC_URL}" --nonce "${nonce}" --watch 2>&1)
        rc=$?
        if [ ${rc} -ne 0 ]; then
            echo "[fund/roe] ${label} transfer FAILED (rc=${rc}):" >&2
            echo "${out}" | tail -6 >&2
            return 1
        fi
        LAST_USED_NONCE_HEX="${nonce}"
    done
    return 0
}

# ── main ─────────────────────────────────────────────────────────────────────
echo
echo "======================================================================"
echo "  Minting ${#NODES[@]} RoE node accounts on ${MADARA_HOST}"
echo "  (deployer: account #1 at ${DEPLOYER_ADDR})"
echo "======================================================================"

ensure_relay_deployer "${KEYVOL}"

{
    echo "# Generated by script3_generate-drone-accounts.sh (PoC2) — do not commit"
    echo "# Madara: ${MADARA_HOST}"
    echo ""
} > "${ENV_FILE}"

# Pass 1: mint + deploy every node.
declare -a DEPLOYED_ADDRS=()
for entry in "${NODES[@]}"; do
    name="${entry%%:*}"; nid="${entry##*:}"
    printf "[mint/%s] (node %s) deploying account..." "${name}" "${nid}"
    result=$(mint_node_account "${name}" "${nid}") || { echo " FAIL"; continue; }
    addr=$(echo "${result}" | cut -d'|' -f1)
    pub=$(echo "${result}" | cut -d'|' -f2)
    ks=$(echo "${result}" | cut -d'|' -f3)

    prefix="${name^^}"
    {
        echo "${prefix}_ID=${nid}"
        echo "${prefix}_ADDR=${addr}"
        echo "${prefix}_PUBKEY=${pub}"
        echo "${prefix}_KEYSTORE=${ks}"
        echo ""
    } >> "${ENV_FILE}"
    DEPLOYED_ADDRS+=( "${addr}" )
    printf " OK  addr=%s\n" "${addr}"
done

echo
echo "[mint/roe] wrote ${ENV_FILE#${REPO_ROOT}/}"
cat "${ENV_FILE}"

# Pass 2: fund every deployed node (non-fatal — account already exists on chain).
echo
echo "[fund/roe] funding ${#DEPLOYED_ADDRS[@]} nodes with ${FUND_AMOUNT_WEI} wei STRK + ETH each..."
i=0
for addr in "${DEPLOYED_ADDRS[@]}"; do
    i=$((i + 1))
    printf "  [%s/%d] %s... " "${i}" "${#DEPLOYED_ADDRS[@]}" "${addr}"
    if fund_node "${addr}"; then printf "OK\n"; else printf "FAIL (node deployed; fund manually)\n"; fi
done