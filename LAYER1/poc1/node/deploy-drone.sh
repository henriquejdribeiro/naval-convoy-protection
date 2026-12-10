#!/usr/bin/env sh
# =============================================================================
# deploy-drone.sh — RELAY-SHIP provisioner node action (runs INSIDE
#                   convoy-deployer-<swarm>).
#
# Ship F (alpha) / ship B (bravo) deploys ONE drone's OZ account on its swarm's
# Madara via the Universal Deployer, signing with the swarm's OWN deployer
# account (Madara genesis #1), self-seeded into /key here — the host never sees
# it. The drone already minted its OWN key in its machine; this only runs the
# deployer-signed UDC tx that gives that key an on-chain account. Prints
# RESULT_ADDR for the orchestrator (script3).
#
# Env in (set by the orchestrator via `docker exec -e`):
#   SWARM         alpha | bravo              (labels only)
#   STARKNET_RPC  http://convoy-madara-<swarm>:9944/rpc/v0.8.1
#   PUBKEY        the drone's STARK public key (constructor calldata)
#   DRONE_ID      1..5  (used as the deterministic deploy salt)
# =============================================================================
set -eu

: "${SWARM:?need SWARM}"
: "${STARKNET_RPC:?need STARKNET_RPC}"
: "${PUBKEY:?need PUBKEY}"
: "${DRONE_ID:?need DRONE_ID}"

# Madara devnet pre-declared OZ account class (same on both swarms).
OZ_ACCOUNT_CLASS_HASH="0xe2eb8f5672af4e6a4e8a8f1b44989685e668489b0a25437733756c5a34a1d6"
# Swarm deployer = Madara genesis account #1 (public devnet key, self-seeded).
ACCOUNT_ADDR="0x055be462e718c4166d656d11f89e341115b8bc82389c3762a10eade04fcb225d"
ACCOUNT_PK="0x077e56c6dc32d40a67f6f7e6625c8dc5e570abe49c0a24e9202e4ae906abcc07"
KEYSTORE_PWD="convoy"

export STARKNET_RPC
export STARKNET_ACCOUNT="/key/account.json"
export STARKNET_KEYSTORE="/key/keystore.json"
export STARKNET_KEYSTORE_PASSWORD="${KEYSTORE_PWD}"

# self-seed the relay deployer account (idempotent; key stays inside /key)
if [ ! -f /key/keystore.json ]; then
    echo "[deploy-drone/${SWARM}] importing relay deployer account #1 into /key (host never sees it)"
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

# UDC deploy, deterministic salt per drone (so the address is stable per did).
salt=$(printf "0x%064x" "${DRONE_ID}")
deploy_out=$(starkli deploy "${OZ_ACCOUNT_CLASS_HASH}" "${PUBKEY}" \
    --salt "${salt}" --rpc "${STARKNET_RPC}" --watch 2>&1) || true
addr=$(echo "${deploy_out}" | grep -E "will be deployed at address" | grep -Eo '0x[0-9a-fA-F]+' | head -n1)
[ -n "${addr}" ] || { echo "[deploy-drone/${SWARM}/${DRONE_ID}] failed to extract address:"; echo "${deploy_out}"; exit 1; }

# starkli --watch can return before the deploy seals; poll class-hash-at the
# predicted address until it is the OZ class (up to ~1 min).
tries=20; ok=0
while [ ${tries} -gt 0 ]; do
    on_chain=$(starkli class-hash-at "${addr}" --rpc "${STARKNET_RPC}" 2>&1 | tail -n1 | tr -d '[:space:]')
    if [ "${on_chain}" = "${OZ_ACCOUNT_CLASS_HASH}" ] || [ "${on_chain}" = "0x00${OZ_ACCOUNT_CLASS_HASH#0x}" ]; then
        ok=1; break
    fi
    tries=$((tries - 1)); sleep 3
done
[ ${ok} -eq 1 ] || { echo "[deploy-drone/${SWARM}/${DRONE_ID}] deploy never sealed at ${addr}"; exit 1; }

echo "RESULT_ADDR=${addr}"
