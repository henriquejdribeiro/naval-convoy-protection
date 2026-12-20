#!/usr/bin/env sh
# =============================================================================
# fund-drones.sh — RELAY-SHIP provisioner node action (runs INSIDE
#                  convoy-deployer-<swarm>), once per swarm.
#
# Funds every freshly-deployed drone with STRK + ETH so its first signed tx
# isn't silently dropped by the sequencer's mempool (Madara charges fees in
# STRK). Signs with the swarm's deployer account (#1), self-seeded into /key.
#
# Preserves the nonce-race-safe pass EXACTLY: Madara's "latest" block can
# briefly trail its mempool right after a --watch returns, which is when
# starkli's auto-nonce fetch races. So we poll the deployer's on-chain nonce
# (curl starknet_getNonce — curl is in the cairo-builder image, so no sidecar
# container is needed) until it ADVANCES past the last-used value, then pass
# --nonce explicitly. Running the WHOLE swarm in one invocation keeps that
# nonce state across drones.
#
# Env in (set by the orchestrator via `docker exec -e`):
#   SWARM         alpha | bravo
#   STARKNET_RPC  http://convoy-madara-<swarm>:9944/rpc/v0.8.1
#   DRONE_ADDRS   space-separated list of deployed drone addresses
# =============================================================================
set -eu

: "${SWARM:?need SWARM}"
: "${STARKNET_RPC:?need STARKNET_RPC}"
: "${DRONE_ADDRS:?need DRONE_ADDRS}"

# Phase 4 Stage 2: swarm deployer = fresh per-run Madara devnet #1 (L2 record).
until [ -f /l2deploy/deployer.env ]; do sleep 1; done
. /l2deploy/deployer.env
ACCOUNT_ADDR="${L2_DEPLOYER_ADDR}"
ACCOUNT_PK="${L2_DEPLOYER_PK}"
OZ_ACCOUNT_CLASS_HASH="0xe2eb8f5672af4e6a4e8a8f1b44989685e668489b0a25437733756c5a34a1d6"
KEYSTORE_PWD="convoy"
# Madara devnet pre-deployed fee tokens (deterministic addresses).
ETH_TOKEN_ADDR="0x049D36570D4e46f48e99674bd3fcc84644DdD6b96F7C741B1562B82f9e004dC7"
STRK_TOKEN_ADDR="0x04718f5a0fc34cc1af16a1cdee98ffb20c31f5cd61d6ab07201858f4287c938d"
FUND_AMOUNT_WEI="1000000000000000000"   # 1 STRK + 1 ETH per drone (generous)

export STARKNET_RPC
export STARKNET_ACCOUNT="/key/account.json"
export STARKNET_KEYSTORE="/key/keystore.json"
export STARKNET_KEYSTORE_PASSWORD="${KEYSTORE_PWD}"

if [ ! -f /key/keystore.json ]; then
    printf '%s' "${ACCOUNT_PK}" | starkli signer keystore from-key /key/keystore.json \
        --private-key-stdin --password "${KEYSTORE_PWD}" --force >/dev/null
    cat > /key/account.json <<EOF
{
  "version": 1,
  "variant": { "type": "open_zeppelin", "version": 1, "public_key": "0x0", "legacy": false },
  "deployment": { "status": "deployed", "class_hash": "${OZ_ACCOUNT_CLASS_HASH}", "address": "${ACCOUNT_ADDR}" }
}
EOF
fi

# Deployer nonce as hex ("0x..") straight from Madara's JSON-RPC (in-actor curl).
deployer_nonce_hex() {
    curl -s -X POST "${STARKNET_RPC}" \
        -H "Content-Type: application/json" \
        --data "{\"jsonrpc\":\"2.0\",\"method\":\"starknet_getNonce\",\"params\":[\"latest\",\"${ACCOUNT_ADDR}\"],\"id\":1}" 2>/dev/null \
        | grep -oE '"result":"0x[0-9a-fA-F]+"' | cut -d'"' -f4
}

n=$(printf '%s\n' ${DRONE_ADDRS} | grep -c .)
echo "[fund/${SWARM}] funding ${n} drones with ${FUND_AMOUNT_WEI} wei STRK + ETH each..."

LAST_USED_NONCE_HEX=""
i=0
for drone_addr in ${DRONE_ADDRS}; do
    i=$((i + 1))
    printf "  [%s/%s] %s... " "${i}" "${n}" "${drone_addr}"
    rc_ok=1
    for token in "${STRK_TOKEN_ADDR}" "${ETH_TOKEN_ADDR}"; do
        attempts=20; nonce=""
        while [ ${attempts} -gt 0 ]; do
            nonce=$(deployer_nonce_hex)
            if [ -n "${nonce}" ] && [ "${nonce}" != "${LAST_USED_NONCE_HEX}" ]; then
                break
            fi
            attempts=$((attempts - 1)); sleep 1
        done
        [ -n "${nonce}" ] || { echo "FAIL (no deployer nonce)"; rc_ok=0; break; }
        if ! starkli invoke "${token}" transfer "${drone_addr}" "${FUND_AMOUNT_WEI}" 0 \
                --rpc "${STARKNET_RPC}" --nonce "${nonce}" --watch >/dev/null 2>&1; then
            echo "FAIL (transfer; drone still deployed, fund manually before submit)"; rc_ok=0; break
        fi
        LAST_USED_NONCE_HEX="${nonce}"
    done
    [ ${rc_ok} -eq 1 ] && echo "OK"
done
