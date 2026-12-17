#!/bin/sh
# ============================================================================
# watch-submit.sh — NODE-SIDE boot watcher for ONE drone machine
# (convoy-machine-<swarm>-<id>, image convoy-prover-api). This is the drone's
# OWN entrypoint: it powers on at bring-up and flies its mission by itself —
# no orchestrator `docker exec`, the mirror of the commander's watch-advance.sh.
#
# LIFECYCLE (all self-driven, each step just waits for the world to be ready):
#   1. VANISH check   — if my fixture marks me lost this mission, stand down.
#   2. identity       — wait for my keystore (the factory mints it in-container
#                       at provisioning; a lost/vanished drone never gets one).
#   3. mission brief  — read the convoy_protocol L2 address from the factory's
#                       published manifest (mounted read-only at /l2meta).
#   4. FLY            — hand off to submit_telemetry.sh, which GATES on the
#                       mission opening on MY OWN L2 node (get_drone_addr != 0),
#                       then stamps (on-chain ts_start) → signs → submits.
#
# Args (from compose `command`):   <swarm>  <drone_id>
#   swarm     alpha | bravo          (→ MISSION_ID 1|2, RPC, manifest file)
#   drone_id  1..5
#
# Env (optional overrides):
#   RPC_URL    default http://convoy-madara-<swarm>:9944/rpc/v0.8.1 (my L2 node)
#   MANIFEST   default /l2meta/convoy_l2_<swarm>.env (factory's published addr)
#   CELLS_SRC  default /mission/cells.json (my own fixture, mounted ro at boot)
#   KEYSTORE   default /key/keystore.json  (my own key, born in-container)
#   KEYSTORE_PWD default convoy
#   POLL       boot poll period, seconds (default 3)
#   GATE_TRIES / GATE_SLEEP  passed through to submit_telemetry's readiness gate
# ============================================================================
set -u

SWARM="${1:?usage: watch-submit.sh <swarm> <drone_id>}"
DRONE_ID="${2:?usage: watch-submit.sh <swarm> <drone_id>}"

case "$SWARM" in
    alpha) MISSION_ID=1 ;;
    bravo) MISSION_ID=2 ;;
    *) echo "[drone-watch] swarm must be alpha|bravo (got '$SWARM')" >&2; exec sleep infinity ;;
esac

# GAME MODE: the human flies me from the 3D world. S enqueues a scan (instant);
# this background DRAINER submits the queued cells one-by-one (sequential nonce).
if [ "${CONVOY_GAME_MODE:-0}" = "1" ]; then
    echo "[drone-watch/${SWARM}/${DRONE_ID}] GAME MODE — scan drainer online (S enqueues, I submit in background)" >&2
    exec sh /app/scan_drainer.sh "$SWARM" "$DRONE_ID"
fi

UP=$(printf '%s' "$SWARM" | tr 'a-z' 'A-Z')
RPC_URL="${RPC_URL:-http://convoy-madara-${SWARM}:9944/rpc/v0.8.1}"
MANIFEST="${MANIFEST:-/l2meta/convoy_l2_${SWARM}.env}"
CELLS_SRC="${CELLS_SRC:-/mission/cells.json}"
KEYSTORE="${KEYSTORE:-/key/keystore.json}"
KEYSTORE_PWD="${KEYSTORE_PWD:-convoy}"
POLL="${POLL:-3}"

log() { echo "[drone-watch/${SWARM}/${DRONE_ID}] $*" >&2; }

log "powering on — my L2 node ${RPC_URL}; I fly my own mission ${MISSION_ID} from boot"

# 1. VANISH: a drone lost on this mission carries a marker fixture and never
#    powers up a submit. Stand down now (submit_telemetry also guards this, but
#    there is no identity/manifest to wait for).
if [ -f "$CELLS_SRC" ] && grep -q '"vanished"[[:space:]]*:[[:space:]]*true' "$CELLS_SRC" 2>/dev/null; then
    log "vanished this mission — standing down (no identity, no submit); swarm HOLDs for lack of me"
    exec sleep infinity
fi

# 2. IDENTITY: wait for my own key (factory provisioning mints it in-container).
log "waiting for my identity (${KEYSTORE})…"
while [ ! -f "$KEYSTORE" ]; do sleep "$POLL"; done
log "identity present"

# 3. MISSION BRIEF: read the convoy_protocol L2 address the factory published.
log "reading the mission brief for convoy_protocol address (${MANIFEST})…"
CONV_ADDR=""
while :; do
    if [ -f "$MANIFEST" ]; then
        CONV_ADDR=$(grep "^CONVOY_PROTOCOL_ADDR_${UP}=" "$MANIFEST" 2>/dev/null | cut -d= -f2 | tr -d '[:space:]')
        [ -n "$CONV_ADDR" ] && break
    fi
    sleep "$POLL"
done
log "convoy_protocol @ ${CONV_ADDR} — now watching the chain for mission open"

# 4. FLY: submit_telemetry gates on the mission opening on my own L2 node, then
#    stamps → signs → submits, entirely in this container.
CONV_ADDR="$CONV_ADDR" \
MISSION_ID="$MISSION_ID" \
DRONE_ID="$DRONE_ID" \
RPC_URL="$RPC_URL" \
KEYSTORE="$KEYSTORE" \
KEYSTORE_PWD="$KEYSTORE_PWD" \
CELLS_SRC="$CELLS_SRC" \
GATE_TRIES="${GATE_TRIES:-120}" \
GATE_SLEEP="${GATE_SLEEP:-$POLL}" \
sh /app/submit_telemetry.sh
rc=$?

if [ "$rc" = 0 ]; then
    log "submitted ✓ — my telemetry is on L2, mission done for me"
else
    log "submit FAILED (rc=${rc}) — see output above"
fi

# Stay up so the container (and its log) persists for the observer / prover.
exec sleep infinity
