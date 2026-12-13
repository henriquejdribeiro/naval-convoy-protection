#!/bin/sh
# ============================================================================
# commander-console.sh — the ship-commander's BRIDGE CONSOLE ("the electric
# device"). A human holding the commander key attaches it whenever they like:
#
#     docker exec -it convoy-commander sh /node/commander-console.sh
#
# It can be opened FROM THE START: it stands by, showing the convoy is not yet
# dual-safe, and the instant the node's watcher raises ADVANCE READY it flips to
# the YES/NO menu. The human's choice is written as the verdict file the watcher
# (watch-advance.sh) is blocking on — the only place a person commits the convoy.
#
# (This is the ATTENDED path. In AUTONOMOUS mode the node writes its own verdict
# before anyone attaches; the console will then simply report it's already decided.)
# ============================================================================
set -u
D=/tmp/commander
PENDING="$D/advance.pending"
DECISION="$D/advance.decision"
STATE="$D/advance.state"
mkdir -p "$D"

echo "CONVOY COMMANDER — bridge console.  Standing by for an ADVANCE decision."
echo "(leave anytime with Ctrl-C; the commander keeps watching the chain on its own)"

# Stand by until the watcher raises a decision — or until we learn it's already
# resolved (autonomous standing order, or a prior answer).
while :; do
    [ -s "$DECISION" ] && { echo; echo "A decision is already recorded ($(cat "$DECISION")). Nothing to do."; exit 0; }
    st=$(cat "$STATE" 2>/dev/null | tr -d '[:space:]' || true)
    case "$st" in
        pending)  break ;;
        advanced) echo; echo "The convoy has already ADVANCED. Nothing to decide."; exit 0 ;;
        denied)   echo; echo "The convoy was already HELD. Nothing to decide.";   exit 0 ;;
    esac
    printf '\r  …convoy not yet dual-safe — waiting for ADVANCE READY   '
    sleep 2
done

# Re-check right before prompting (close the tiny race with an autonomous verdict).
[ -s "$DECISION" ] && { echo; echo "A decision is already recorded ($(cat "$DECISION")). Nothing to do."; exit 0; }

echo; echo
echo "=============================================================="
echo "          CONVOY COMMANDER  —  ADVANCE AUTHORIZATION"
echo "=============================================================="
sed 's/^/   /' "$PENDING" 2>/dev/null
echo "--------------------------------------------------------------"
echo "Both swarms have been cryptographically verified DUAL-SAFE on"
echo "L1. You hold the commander key. Issue the ADVANCE order?"
echo
echo "   1) AUTHORIZE ADVANCE   (sign + broadcast with the commander key)"
echo "   2) DENY / HOLD"
echo
printf "Select 1 or 2: "
read choice
case "$choice" in
    1) echo yes > "$DECISION"; echo "  ✓ ADVANCE AUTHORIZED — order dispatched to the convoy." ;;
    2) echo no  > "$DECISION"; echo "  ✗ HELD — the convoy will not advance." ;;
    *) echo "  Unrecognized selection — no decision recorded. Re-run to decide."; exit 1 ;;
esac
