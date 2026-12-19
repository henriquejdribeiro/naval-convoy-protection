#!/bin/sh
# =============================================================================
# deploy-l1.sh — L1 FACTORY action: deploy the convoy contracts.
#
# Runs INSIDE convoy-deploy-l1 (foundry + the factory owner key at /key/pk).
# This is the exact forge job that used to live in the deploy-l1 compose
# entrypoint; it now lives with the actor that signs it. script1 brings the
# actor up (sleep infinity) and execs this once, at the same point it used to
# `compose run --rm deploy-l1`. Signs with the owner key (never on the CLI),
# broadcasts to ship D's RPC.
#
# Env (passed by script1 via `docker exec -e`):
#   L1_RPC                    default http://ship-d:8545 (the deploy path)
#   COMMANDER_ADDR            minted commander EOA  (DeployL1.s.sol)
#   ALPHA_RELAY_ADDR          minted alpha relay    (DeployL1.s.sol)
#   BRAVO_RELAY_ADDR          minted bravo relay    (DeployL1.s.sol)
#   STARK_VERIFIER_ADDR       placeholder, re-wired in script1 [2b]
#   STARKNET_CORE_ADDR_ALPHA  real core (bootstrapper)
#   STARKNET_CORE_ADDR_BRAVO  real core (bootstrapper)
#   CONVOY_SPEED              default 100
# =============================================================================
set -e

: "${L1_RPC:=http://ship-d:8545}"
: "${CONVOY_SPEED:=100}"
export FOUNDRY_PROFILE="${FOUNDRY_PROFILE:-default}"
export COMMANDER_ADDR ALPHA_RELAY_ADDR BRAVO_RELAY_ADDR STARK_VERIFIER_ADDR \
       STARKNET_CORE_ADDR_ALPHA STARKNET_CORE_ADDR_BRAVO CONVOY_SPEED MISSION_OWNER_ADDR

WS=/workspace
cd "$WS"
[ -s /key/pk ] || { echo "[deploy-l1] owner key volume empty — run script1 first" >&2; exit 1; }

echo "[deploy-l1] installing forge dependencies"
mkdir -p lib
[ -f lib/forge-std/src/Script.sol ] \
  || git clone --depth 1 --branch v1.9.4 https://github.com/foundry-rs/forge-std lib/forge-std
[ -f lib/openzeppelin-contracts/contracts/access/Ownable.sol ] \
  || git clone --depth 1 --branch v5.0.2 https://github.com/OpenZeppelin/openzeppelin-contracts lib/openzeppelin-contracts

echo "[deploy-l1] building"
forge build

echo "[deploy-l1] deploying convoy contracts (rpc ${L1_RPC})"
forge script script/DeployL1.s.sol \
  --rpc-url "$L1_RPC" \
  --private-key "$(cat /key/pk)" \
  --broadcast | tee "$WS/deploy-l1.log"

echo "[deploy-l1] L1 contracts deployed"

# ── Publish the DEPLOY RECORD: the real on-chain addresses, parsed from this
#    broadcast's OWN log, into the shared convoy-l1-deployments volume. Single
#    source of truth every node reads at runtime (Phase 1). Parsing the deploy
#    output (not local.env) means a fresh deployer's addresses flow here
#    automatically in Step B.
mkdir -p /deploy
REG=$(grep -E "Registry[[:space:]]+deployed at:"  "$WS/deploy-l1.log" | grep -oE '0x[0-9a-fA-F]{40}' | head -1)
VER=$(grep -E "Verifier[[:space:]]+deployed at:"  "$WS/deploy-l1.log" | grep -oE '0x[0-9a-fA-F]{40}' | head -1)
CL=$(grep  -E "CommandLog[[:space:]]+deployed at:" "$WS/deploy-l1.log" | grep -oE '0x[0-9a-fA-F]{40}' | head -1)
[ -n "$REG" ] && [ -n "$VER" ] && [ -n "$CL" ] || { echo "[deploy-l1] FAILED to parse deployed addresses from log" >&2; exit 1; }
cat > /deploy/addresses.env <<EOF
export REGISTRY_ADDR=$REG
export CONVOY_VERIFIER_ADDR=$VER
export VERIFIER_ADDR=$VER
export COMMAND_LOG_ADDR=$CL
export COMMANDLOG_ADDR=$CL
EOF
echo "[deploy-l1] deploy record → /deploy/addresses.env"
echo "[deploy-l1]   Registry   $REG"
echo "[deploy-l1]   Verifier   $VER"
echo "[deploy-l1]   CommandLog $CL"
