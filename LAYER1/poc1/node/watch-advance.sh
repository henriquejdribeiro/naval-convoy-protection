#!/bin/sh

# ── game mode: the human drives this from the 3D world; hold here ──
if [ "${CONVOY_GAME_MODE:-0}" = "1" ]; then
  echo "[commander-watch] GAME MODE — held; the human drives this from the 3D world (no autonomous action)"
  exit 0
fi
# ============================================================================
# watch-advance.sh — COMMANDER node watcher. The commander's OWN boot process
# (launched by compose as this container's entrypoint — NOT by any host script).
# It is always watching the chain from bring-up; the operator triggers nothing.
#
# Runs INSIDE convoy-commander (foundry image: has `cast`; mounts the commander's
# own key at /key/pk and /node:ro). It is the autonomous human↔chain interface:
#
#   1. WATCH   poll L1 Registry.isDualSafe(alpha,bravo) from boot until TRUE.
#              (contracts don't exist yet at boot → calls just fail → keep waiting)
#   2. RAISE   write a DECISION-PENDING file + print "ADVANCE READY". Does NOT advance.
#   3. DECIDE  the verdict (yes|no) arrives as $DECISION, from exactly one of:
#                • AUTONOMOUS — the node's OWN standing order (AUTO_DECISION in this
#                  container's env): the "fast human inside the container". (demo/cli)
#                • ATTENDED   — a real person, via either front-end to the same file:
#                    console:  docker exec -it convoy-commander sh /node/commander-console.sh
#                    game UI :  the ship-commander button (serve.py) writes the same file
#   4. ACT     on "yes" the commander issues ADVANCE for itself (advance.sh, its own key).
#              on "no" it HOLDS. Then it idles (the compose wrapper keeps the container up).
#
#   env (from compose): REGISTRY_ADDR, COMMAND_LOG_ADDR, L1_RPC, ALPHA, BRAVO, SPEED
#        AUTO_DECISION (yes|no|<empty>|human)  — the node's standing order.
#              empty/human = ATTENDED (wait for console or game button).
#        POLL (poll seconds, default 4)
#   key: /key/pk
# ============================================================================
set -u

: "${REGISTRY_ADDR:?need REGISTRY_ADDR}"
: "${COMMAND_LOG_ADDR:?need COMMAND_LOG_ADDR}"
: "${L1_RPC:?need L1_RPC}"
ALPHA="${ALPHA:-1}"; BRAVO="${BRAVO:-2}"; SPEED="${SPEED:-100}"
POLL="${POLL:-4}"
AUTO_DECISION="$(printf '%s' "${AUTO_DECISION:-}" | tr 'A-Z' 'a-z' | tr -d '[:space:]')"

D=/tmp/commander
mkdir -p "$D"
PENDING="$D/advance.pending"
DECISION="$D/advance.decision"
STATE="$D/advance.state"

log() { echo "[commander-watch] $*"; }

bool_call() {   # bool_call ADDR SIG [args…] → true/false/'' , tolerating not-yet-deployed
    addr="$1"; sig="$2"; shift 2
    cast call "$addr" "$sig" "$@" --rpc-url "$L1_RPC" 2>/dev/null | tr -d '[:space:]' || true
}

# fresh start each boot — never act on a stale verdict from a previous mission
rm -f "$PENDING" "$DECISION" "$STATE"
echo watching > "$STATE"
log "autonomous commander online — watching Registry $REGISTRY_ADDR for isDualSafe($ALPHA,$BRAVO) every ${POLL}s…"

# 1. WATCH — block from boot until BOTH swarm verdicts have settled on L1.
#    isDualSafe is the authoritative gate; it is only true once isMissionSafe
#    holds for BOTH missions, so there is no partial/transient false-positive.
a_announced=0; b_announced=0
while :; do
    ds=$(bool_call "$REGISTRY_ADDR" "isDualSafe(uint256,uint256)(bool)" "$ALPHA" "$BRAVO")
    # nice progress: announce each flank the first time it turns safe
    if [ "$a_announced" = 0 ]; then
        [ "$(bool_call "$REGISTRY_ADDR" "isMissionSafe(uint256)(bool)" "$ALPHA")" = "true" ] && { log "mission $ALPHA verified SAFE on L1"; a_announced=1; }
    fi
    if [ "$b_announced" = 0 ]; then
        [ "$(bool_call "$REGISTRY_ADDR" "isMissionSafe(uint256)(bool)" "$BRAVO")" = "true" ] && { log "mission $BRAVO verified SAFE on L1"; b_announced=1; }
    fi
    [ "$ds" = "true" ] && break
    sleep "$POLL"
done

# 2. RAISE decision-pending — the console / game button read this context
{
    echo "mission_alpha=$ALPHA"
    echo "mission_bravo=$BRAVO"
    echo "dual_safe=true"
    echo "command_log=$COMMAND_LOG_ADDR"
    echo "raised_at_block=$(cast block-number --rpc-url "$L1_RPC" 2>/dev/null || echo '?')"
} > "$PENDING"
echo pending > "$STATE"
log "================= ADVANCE READY ================="
log "both swarms cryptographically verified DUAL-SAFE on L1 (missions $ALPHA + $BRAVO)."

# 3. DECIDE
if [ -n "$AUTO_DECISION" ] && [ "$AUTO_DECISION" != "human" ]; then
    log "AUTONOMOUS: no person on the bridge — commander applies standing order: ${AUTO_DECISION}"
    printf '%s' "$AUTO_DECISION" > "$DECISION"
else
    log "ATTENDED: AWAITING COMMANDER AUTHORIZATION — a human holding the commander key decides."
    log "  console:  docker exec -it convoy-commander sh /node/commander-console.sh"
    log "  (or the ship-commander button in the 3D world)"
fi
log "================================================="

# wait for the verdict file — written by the node (autonomous) OR a human/button
while [ ! -s "$DECISION" ]; do sleep 1; done
verdict=$(tr -d '[:space:]' < "$DECISION" | tr 'A-Z' 'a-z')

# 4. ACT
case "$verdict" in
    yes|y|advance|authorize)
        echo authorized > "$STATE"
        log "commander AUTHORIZED — issuing ADVANCE (signed with the commander's own key)"
        if REGISTRY_ADDR="$REGISTRY_ADDR" COMMAND_LOG_ADDR="$COMMAND_LOG_ADDR" L1_RPC="$L1_RPC" \
               ALPHA="$ALPHA" BRAVO="$BRAVO" SPEED="$SPEED" sh /node/advance.sh; then
            echo advanced > "$STATE"
        else
            echo error > "$STATE"; log "advance.sh failed — see output above"
        fi
        ;;
    *)
        echo denied > "$STATE"
        log "commander DENIED — convoy HOLDS by commander order (no advance issued)"
        ;;
esac
rm -f "$PENDING"
