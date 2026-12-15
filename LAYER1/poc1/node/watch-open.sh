#!/bin/sh

# ── game mode: the human drives this from the 3D world; hold here ──
if [ "${CONVOY_GAME_MODE:-0}" = "1" ]; then
  echo "[commander-open] GAME MODE — held; the human drives this from the 3D world (no autonomous action)"
  exit 0
fi
# ============================================================================
# watch-open.sh — COMMANDER node watcher #1 (the LAUNCH button). The commander's
# OWN boot process (launched by compose ALONGSIDE watch-advance.sh — NOT by any
# host script). Autonomous counterpart of the dockside openMission that used to
# live in script4.
#
# Where watch-advance is REACTIVE (waits for the isDualSafe VERDICT, then decides
# whether to ADVANCE), watch-open is PROACTIVE: it issues the mission LAUNCH once
# the dockside provisioning is done. Its precondition is EXACTLY openMission()'s
# on-chain requires: each mission registered (missionTsStart != 0) + L2 bound
# (convoyProtocolL2 != 0) + not already opened (missionOpened == false).
#
#   1. WATCH   poll L1 until BOTH missions are registered + configured.
#   2. RAISE   write an OPEN-PENDING file + print "OPEN READY". Does NOT open.
#   3. DECIDE  verdict (yes|no) from exactly one of:
#                • AUTONOMOUS — the node's OWN standing order (AUTO_OPEN_DECISION
#                  in this container's env): the "fast human inside". (demo/cli)
#                • ATTENDED   — a human/game button writing /tmp/commander/open.decision
#                  (the ship-commander OPEN button in the 3D world).
#   4. ACT     on "yes" fire Registry.openMission for each still-unopened mission
#              (open-mission.sh, the commander's own key). "no" HOLDS at dockside.
#
#   env (from compose): REGISTRY_ADDR, L1_RPC, ALPHA, BRAVO, [FEE], [POLL]
#        AUTO_OPEN_DECISION (yes|no|<empty>|human) — the node's standing order.
#              empty/human = ATTENDED (wait for console or game button).
#   key: /key/pk
# ============================================================================
set -u

: "${REGISTRY_ADDR:?need REGISTRY_ADDR}"
: "${L1_RPC:?need L1_RPC}"
ALPHA="${ALPHA:-1}"; BRAVO="${BRAVO:-2}"
FEE="${FEE:-0.1ether}"
POLL="${POLL:-4}"
AUTO_OPEN_DECISION="$(printf '%s' "${AUTO_OPEN_DECISION:-}" | tr 'A-Z' 'a-z' | tr -d '[:space:]')"

D=/tmp/commander
mkdir -p "$D"
PENDING="$D/open.pending"
DECISION="$D/open.decision"
STATE="$D/open.state"

log() { echo "[commander-open] $*"; }

# first output token only — strips cast's "123 [1.2e2]" annotation; '' if the
# call fails (contracts not deployed yet at boot → keep waiting)
uint_call() {
    addr="$1"; sig="$2"; shift 2
    cast call "$addr" "$sig" "$@" --rpc-url "$L1_RPC" 2>/dev/null | awk 'NR==1{print $1}' || true
}
bool_call() {
    addr="$1"; sig="$2"; shift 2
    cast call "$addr" "$sig" "$@" --rpc-url "$L1_RPC" 2>/dev/null | tr -d '[:space:]' || true
}

provisioned() {   # mid → "yes" if registered (tsStart!=0) AND L2-configured (convoyProtocolL2!=0)
    ts=$(uint_call "$REGISTRY_ADDR" "missionTsStart(uint256)(uint64)" "$1")
    l2=$(uint_call "$REGISTRY_ADDR" "convoyProtocolL2(uint256)(uint256)" "$1")
    [ -n "$ts" ] && [ "$ts" != "0" ] && [ -n "$l2" ] && [ "$l2" != "0" ] && echo yes
}
opened() {        # mid → "true"/"false"/''
    bool_call "$REGISTRY_ADDR" "missionOpened(uint256)(bool)" "$1"
}

# fresh start each boot — never act on a stale verdict from a previous mission
rm -f "$PENDING" "$DECISION" "$STATE"
echo watching > "$STATE"
log "autonomous commander online — watching Registry $REGISTRY_ADDR for missions $ALPHA + $BRAVO to be registered + configured every ${POLL}s…"

# 1. WATCH — block from boot until BOTH missions are provisioned (dockside done).
a_announced=0; b_announced=0
while :; do
    if [ "$a_announced" = 0 ] && [ "$(provisioned "$ALPHA")" = yes ]; then log "mission $ALPHA registered + configured on L1"; a_announced=1; fi
    if [ "$b_announced" = 0 ] && [ "$(provisioned "$BRAVO")" = yes ]; then log "mission $BRAVO registered + configured on L1"; b_announced=1; fi
    [ "$a_announced" = 1 ] && [ "$b_announced" = 1 ] && break
    sleep "$POLL"
done

# 2. RAISE open-pending — the console / game button read this context
{
    echo "mission_alpha=$ALPHA"
    echo "mission_bravo=$BRAVO"
    echo "provisioned=true"
    echo "registry=$REGISTRY_ADDR"
    echo "raised_at_block=$(cast block-number --rpc-url "$L1_RPC" 2>/dev/null || echo '?')"
} > "$PENDING"
echo pending > "$STATE"
log "================= OPEN READY ================="
log "both missions registered + configured at dockside — ready to LAUNCH (openMission → L1→L2)."

# 3. DECIDE
if [ -n "$AUTO_OPEN_DECISION" ] && [ "$AUTO_OPEN_DECISION" != "human" ]; then
    log "AUTONOMOUS: no person on the bridge — commander applies standing order: ${AUTO_OPEN_DECISION}"
    printf '%s' "$AUTO_OPEN_DECISION" > "$DECISION"
else
    log "ATTENDED: AWAITING COMMANDER LAUNCH — a human holding the commander key decides."
    log "  (the ship-commander OPEN button in the 3D world writes $DECISION)"
fi
log "=============================================="

# wait for the verdict file — written by the node (autonomous) OR a human/button
while [ ! -s "$DECISION" ]; do sleep 1; done
verdict=$(tr -d '[:space:]' < "$DECISION" | tr 'A-Z' 'a-z')

# 4. ACT
case "$verdict" in
    yes|y|open|launch|authorize)
        echo authorized > "$STATE"
        log "commander AUTHORIZED LAUNCH — firing openMission for each mission (commander's own key)"
        rc=0
        for mid in "$ALPHA" "$BRAVO"; do
            if [ "$(opened "$mid")" = "true" ]; then
                log "mission $mid already open — skipping"
                continue
            fi
            if REGISTRY_ADDR="$REGISTRY_ADDR" MISSION_ID="$mid" L1_RPC="$L1_RPC" FEE="$FEE" sh /node/open-mission.sh; then
                log "mission $mid OPEN ✓"
            else
                rc=1; log "open FAILED for mission $mid — see output above"
            fi
        done
        if [ "$rc" = 0 ]; then
            echo opened > "$STATE"
            log "both missions OPEN — convoy launched to L2"
        else
            echo error > "$STATE"
        fi
        ;;
    *)
        echo denied > "$STATE"
        log "commander HELD at dockside — missions NOT opened (no launch issued)"
        ;;
esac
rm -f "$PENDING"
