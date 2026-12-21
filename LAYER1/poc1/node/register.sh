#!/bin/sh
# ============================================================================
# register.sh — COMMANDER node action #1: anchor the mission on L1.
# Runs inside convoy-commander (the commander's own standing container): holds
# the commander key (/key/pk) + cast, and calls Registry.register for itself —
# records the spec, per-drone areas, ts_start and the 5 drone L2 addresses on
# the base chain. This is the L1 ANCHOR only; it does NOT send to L2 (that's
# open-mission.sh, the separate "swarm ready" order).
#
#   env: REGISTRY_ADDR, MISSION_ID, SPEC, DRONES, TS_START, L1_RPC
#        SPEC   = MissionSpec tuple literal "(areaHash,zoneX,zoneY,zoneW,zoneH,
#                 nDrones,stripWidth,coverageMin,pMin,timeWindow)"
#        DRONES = fixed-size uint256[5] literal "[a0,a1,a2,a3,a4]"
#   key: /key/pk  (the commander's EVM private key, ship-D volume)
# ============================================================================
set -eu

# Phase 1: load the REAL dynamic L1 addresses from the deploy record.
# Under `docker exec` (game mode) the container env still holds the stale
# hardcoded REGISTRY_ADDR/COMMAND_LOG_ADDR; sourcing here overrides them with
# the actually-deployed ones (the autonomous entrypoint already sources this).
[ -f /deploy/addresses.env ] && . /deploy/addresses.env

: "${REGISTRY_ADDR:?need REGISTRY_ADDR}"
: "${MISSION_ID:?need MISSION_ID}"
: "${SPEC:?need SPEC}"
: "${DRONES:?need DRONES}"
: "${TS_START:?need TS_START}"
: "${L1_RPC:?need L1_RPC}"
[ -s /key/pk ] || { echo "[register] commander key /key/pk missing" >&2; exit 1; }
PK=$(cat /key/pk)

echo "[register/${MISSION_ID}] Registry.register(mid, spec, drones, ts_start=${TS_START})  (L1 anchor; no L2 send)"
# SPEC/DRONES are single pre-built args → parens/brackets survive (cast is called
# directly here, no sh -c re-parse). --legacy: Clique/QBFT seals type-0 txs.
cast send "${REGISTRY_ADDR}" \
    "register(uint256,(bytes32,uint32,uint32,uint32,uint32,uint8,uint32,uint16,uint16,uint64),uint256[5],uint256)" \
    "${MISSION_ID}" "${SPEC}" "${DRONES}" "${TS_START}" \
    --private-key "${PK}" --rpc-url "${L1_RPC}" --legacy 2>&1 | tail -3
