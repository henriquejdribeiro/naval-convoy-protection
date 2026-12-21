#!/bin/sh
# ============================================================================
# advance.sh — COMMANDER node action. Runs inside a foundry container that
# mounts the commander's OWN key (convoy-ship-d-key → /key/pk) + has `cast`,
# on the convoy-l1 network. This is the commander acting for itself: it reads
# the L1 gate, re-verifies the convoy is dual-safe, and issues ADVANCE signed
# with its own key — no operator signs on its behalf.
#
# The orchestrator only SENSES the condition (polls isDualSafe, watches the
# provers) and then invokes this file. In the event-driven endgame a DualSafe
# L1 event triggers it directly; the commander's action lives here either way.
#
#   env: REGISTRY_ADDR, COMMAND_LOG_ADDR, L1_RPC, ALPHA, BRAVO, SPEED
#   key: /key/pk  (the commander's EVM private key, ship-D volume)
# ============================================================================
set -eu

# Phase 1: load the REAL dynamic L1 addresses from the deploy record.
# Under `docker exec` (game mode) the container env still holds the stale
# hardcoded REGISTRY_ADDR/COMMAND_LOG_ADDR; sourcing here overrides them with
# the actually-deployed ones (the autonomous entrypoint already sources this).
[ -f /deploy/addresses.env ] && . /deploy/addresses.env

: "${REGISTRY_ADDR:?need REGISTRY_ADDR}"
: "${COMMAND_LOG_ADDR:?need COMMAND_LOG_ADDR}"
: "${L1_RPC:?need L1_RPC}"
ALPHA="${ALPHA:-1}"
BRAVO="${BRAVO:-2}"
SPEED="${SPEED:-100}"
[ -s /key/pk ] || { echo "[advance] commander key /key/pk missing" >&2; exit 1; }

# read-only L1 call, whitespace-trimmed
c() { cast call "$@" --rpc-url "$L1_RPC" | tr -d '[:space:]'; }

# 1. the commander reads the L1 gate FOR ITSELF
msa=$(c "$REGISTRY_ADDR" "isMissionSafe(uint256)(bool)" "$ALPHA")
msb=$(c "$REGISTRY_ADDR" "isMissionSafe(uint256)(bool)" "$BRAVO")
ds=$(c "$REGISTRY_ADDR" "isDualSafe(uint256,uint256)(bool)" "$ALPHA" "$BRAVO")
ac0=$(c "$COMMAND_LOG_ADDR" "advanceCount()(uint256)")
echo "[advance] L1 settlement:"
echo "    isMissionSafe($ALPHA)  = $msa"
echo "    isMissionSafe($BRAVO)  = $msb"
echo "    isDualSafe($ALPHA,$BRAVO) = $ds"
echo "    advanceCount (before)   = $ac0"

# 2. the commander's own guard — refuse unless dual-safe
[ "$ds" = "true" ] || { echo "[advance] convoy NOT dual-safe on L1 — holding (no advance)" >&2; exit 1; }

# 3. issue ADVANCE, signed with the commander's own key
echo "[advance] dual-safe — commander ordering ADVANCE (speed $SPEED, CommandLog $COMMAND_LOG_ADDR)"
PK=$(cat /key/pk)
cast send "$COMMAND_LOG_ADDR" "advance(uint256,uint256,uint256)" "$ALPHA" "$BRAVO" "$SPEED" \
    --rpc-url "$L1_RPC" --private-key "$PK" --legacy 2>&1 | tail -3

# 4. confirm the command took (advanceCount incremented)
ac1=$(c "$COMMAND_LOG_ADDR" "advanceCount()(uint256)")
echo "[advance] advanceCount (after) = $ac1"
[ "$ac1" != "$ac0" ] || { echo "[advance] FAILED — advanceCount did not increment ($ac0 -> $ac1)" >&2; exit 1; }
echo "[advance] DONE — convoy dual-safe + commander advanced (advanceCount $ac0 -> $ac1)."
