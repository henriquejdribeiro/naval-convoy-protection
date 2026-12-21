#!/bin/sh
# ============================================================================
# open-mission.sh — COMMANDER node action #2: open the mission to L2.
# Runs inside convoy-commander with the commander's own key (/key/pk) + cast.
# Calls Registry.openMission, which fires the L1→L2 open_mission message through
# the swarm's real Starknet core (sendMessageToL2) — the "swarm is ready to
# start the mission" order. Separate from register.sh so the L1 anchor and the
# L1→L2 trigger are two distinct commander actions.
#
#   env: REGISTRY_ADDR, MISSION_ID, L1_RPC, [FEE]
#        FEE = L1→L2 delivery fee forwarded as msg.value (default 0.1ether)
#   key: /key/pk  (the commander's EVM private key, ship-D volume)
# ============================================================================
set -eu

# Phase 1: load the REAL dynamic L1 addresses from the deploy record.
# Under `docker exec` (game mode) the container env still holds the stale
# hardcoded REGISTRY_ADDR/COMMAND_LOG_ADDR; sourcing here overrides them with
# the actually-deployed ones (the autonomous entrypoint already sources this).
[ -f /deploy/addresses.env ] && . /deploy/addresses.env

: "${REGISTRY_ADDR:?need REGISTRY_ADDR}"
MISSION_ID="${1:-${MISSION_ID:-}}"   # game passes it as an arg; watcher sets the env
: "${MISSION_ID:?need MISSION_ID (arg or env)}"
: "${L1_RPC:?need L1_RPC}"
FEE="${FEE:-0.1ether}"
[ -s /key/pk ] || { echo "[open-mission] commander key /key/pk missing" >&2; exit 1; }
PK=$(cat /key/pk)

echo "[open-mission/${MISSION_ID}] Registry.openMission(${MISSION_ID}) --value ${FEE}"
echo "[open-mission/${MISSION_ID}]   → fires the real Starknet core sendMessageToL2(...) → L1→L2 open_mission"
cast send "${REGISTRY_ADDR}" "openMission(uint256)" "${MISSION_ID}" \
    --value "${FEE}" --private-key "${PK}" --rpc-url "${L1_RPC}" --legacy 2>&1 | tail -3
