#!/bin/sh
# ============================================================================
# append_scan_one.sh — GAME (ENQUEUE). One S-press = snap the scanned cell and
# QUEUE it for this drone's background drainer (scan_drainer.sh, launched by
# watch-submit.sh in game mode), then return IMMEDIATELY. No on-chain call here
# → the browser never waits on block confirmation. The drainer submits queued
# cells one-by-one with a strictly sequential nonce and records each confirmed
# cell in /tmp/game_cells.json for finalize (T).
#
# args:  <swarm> <drone_id> <lon_e7_raw> <lat_e7_raw> <p_contact>
# ============================================================================
set -eu
SWARM="${1:?swarm}"; DRONE_ID="${2:?drone_id}"; XR="${3:?lon_e7}"; YR="${4:?lat_e7}"; PC="${5:?p_contact}"
case "$SWARM" in
  alpha) CELL=500000 ;;
  bravo) CELL=1000000 ;;
  *) echo "[scan] swarm must be alpha|bravo (got '$SWARM')" >&2; exit 2 ;;
esac

# Snap to the accounting grid now (cheap, deterministic); stamp the wall-clock
# epoch of THIS scan so the drainer can anchor ts = ts_start + (now - t0).
X=$(( (XR + CELL / 2) / CELL * CELL ))
Y=$(( (YR + CELL / 2) / CELL * CELL ))
NOW=$(date +%s)

Q=/tmp/scan_queue
printf '%s %s %s %s\n' "$X" "$Y" "$PC" "$NOW" >> "$Q"     # one line per cell: X Y PC NOW
N=$(wc -l < "$Q" 2>/dev/null | tr -d ' ')
echo "[scan/${SWARM}/${DRONE_ID}] queued cell x=${X} y=${Y} p=${PC}  (${N} in queue — drainer submitting in background)"
