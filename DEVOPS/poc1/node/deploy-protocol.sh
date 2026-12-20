#!/usr/bin/env sh
# =============================================================================
# deploy-protocol.sh — FACTORY node action (runs INSIDE convoy-deployer-protocol).
#
# The factory (devops) establishes the L2 convoy_protocol contract on a swarm's
# Madara BEFORE the convoy sails: declare + deploy, signing with its OWN deployer
# account (Madara genesis account #1), self-seeded into /key here — the host
# never sees or holds it. Prints the resulting class hash + contract address on
# stdout as RESULT_* lines for the orchestrator (script2) to record.
#
# This is the factory/sea boundary. The factory installs the PROTOCOL code; from
# script3 on, each swarm's relay ship (convoy-deployer-alpha/bravo) provisions
# its own drone accounts.
#
# Env in (set by the orchestrator via `docker exec -e`):
#   SWARM         alpha | bravo              (labels only)
#   STARKNET_RPC  http://convoy-madara-<swarm>:9944/rpc/v0.8.1
#   L1_COMMANDER  the L1 Registry address    (open_mission l1_handler from_address)
# =============================================================================
set -eu

: "${SWARM:?need SWARM}"
: "${STARKNET_RPC:?need STARKNET_RPC}"
: "${L1_COMMANDER:?need L1_COMMANDER}"

# ── Factory deployer identity = Madara devnet genesis account #1 ─────────────
# Public, well-known devnet key. Imported into the factory's OWN key volume on
# first use (idempotent); the host never sees it.
# Phase 4 Stage 2: deployer = the fresh per-run Madara devnet #1, captured at
# seed time into the shared L2 record (no well-known key). Class hash is
# seed-independent (only the pubkey→address changes).
until [ -f /l2deploy/deployer.env ]; do sleep 1; done
. /l2deploy/deployer.env
ACCOUNT_ADDR="${L2_DEPLOYER_ADDR}"
ACCOUNT_PK="${L2_DEPLOYER_PK}"
ACCOUNT_CLASS="0xe2eb8f5672af4e6a4e8a8f1b44989685e668489b0a25437733756c5a34a1d6"

SIERRA="/target/dev/convoy_protocol_ConvoyProtocol.contract_class.json"

export STARKNET_RPC
export STARKNET_ACCOUNT="/key/account.json"
export STARKNET_KEYSTORE="/key/keystore.json"
export STARKNET_KEYSTORE_PASSWORD="convoy"

# ── Self-seed the deployer keystore (idempotent; key stays inside /key) ──────
if [ ! -f /key/keystore.json ]; then
    echo "[deploy-protocol/${SWARM}] importing factory deployer account #1 into /key (host never sees it)"
    printf '%s' "${ACCOUNT_PK}" | starkli signer keystore from-key /key/keystore.json \
        --private-key-stdin --password convoy --force >/dev/null
    cat > /key/account.json <<EOF
{
  "version": 1,
  "variant": { "type": "open_zeppelin", "version": 1, "public_key": "0x0", "legacy": false },
  "deployment": { "status": "deployed", "class_hash": "${ACCOUNT_CLASS}", "address": "${ACCOUNT_ADDR}" }
}
EOF
fi

echo "[deploy-protocol/${SWARM}] RPC ${STARKNET_RPC}"

# 1. Class hash — deterministic; do NOT scrape declare stdout.
echo "[deploy-protocol/${SWARM}] computing class hash..."
class_hash=$(starkli class-hash "${SIERRA}" 2>/dev/null | tail -n1 | tr -d '[:space:]')
[ -n "${class_hash}" ] || { echo "[deploy-protocol/${SWARM}] failed to compute class hash"; exit 1; }
echo "[deploy-protocol/${SWARM}] class_hash: ${class_hash}"

# 2. Declare. --compiler-path = the baked sierra-compile matching Madara, so the
#    compiled_class_hash Madara recomputes agrees (no CASM file passed). Idempotent.
echo "[deploy-protocol/${SWARM}] declaring convoy_protocol..."
starkli declare "${SIERRA}" \
    --compiler-path /usr/local/bin/starknet-sierra-compile \
    --rpc "${STARKNET_RPC}" --watch 2>&1 | tail -3 || true

# 3. Wait until the class is actually queryable (--watch can return early).
echo "[deploy-protocol/${SWARM}] waiting for class to be declared on-chain..."
declared=0; tries=24
while [ ${tries} -gt 0 ]; do
    if starkli class-by-hash "${class_hash}" --rpc "${STARKNET_RPC}" >/dev/null 2>&1; then
        declared=1; echo "[deploy-protocol/${SWARM}] class is declared ✓"; break
    fi
    tries=$((tries - 1)); sleep 5
done
[ ${declared} -eq 1 ] || { echo "[deploy-protocol/${SWARM}] ERROR: declare never settled"; exit 1; }

# 4. Deploy via UDC. constructor(l1_commander) = the L1 Registry address, which
#    is the from_address of the open_mission L1->L2 message (NOT the commander EOA).
echo "[deploy-protocol/${SWARM}] deploying contract (l1_commander=${L1_COMMANDER})..."
deploy_out=$(starkli deploy "${class_hash}" "${L1_COMMANDER}" \
    --rpc "${STARKNET_RPC}" --watch 2>&1) || true
echo "${deploy_out}" | tail -5
contract_addr=$(echo "${deploy_out}" | grep -E "deployed at address" | grep -Eo '0x[0-9a-fA-F]{40,}' | head -n1)
[ -n "${contract_addr}" ] || { echo "[deploy-protocol/${SWARM}] failed to extract contract address"; exit 1; }
echo "[deploy-protocol/${SWARM}] contract_addr: ${contract_addr}"

# 5. Smoke test — safe_count(0) returns 0 on a live contract (non-fatal).
echo "[deploy-protocol/${SWARM}] smoke test: safe_count(0) (expect 0x0)..."
tries=10
while [ ${tries} -gt 0 ]; do
    if starkli call "${contract_addr}" safe_count 0 --rpc "${STARKNET_RPC}" 2>/dev/null \
         | grep -q '0x0000000000000000000000000000000000000000000000000000000000000000'; then
        echo "[deploy-protocol/${SWARM}] smoke OK"; break
    fi
    tries=$((tries - 1)); sleep 3
done

# 6. Report to the orchestrator (parsed by script2).
echo "RESULT_CLASS_HASH=${class_hash}"
echo "RESULT_CONTRACT_ADDR=${contract_addr}"
