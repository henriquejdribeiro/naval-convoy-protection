#!/bin/sh
# ============================================================================
# scan_drainer.sh — GAME background submitter for ONE drone. Launched by
# watch-submit.sh in game mode (runs as PID 1, never exits). Drains
# /tmp/scan_queue (lines the S-key enqueues: "X Y PC NOW") and submits each as
# one append_scan with a STRICTLY SEQUENTIAL nonce (--watch for correctness on a
# sequencer that rejects nonce gaps), recording every confirmed cell in
# /tmp/game_cells.json so finalize (T) signs exactly the on-chain set.
#
# Only this single process writes the account's nonce → no races. The browser
# returns the instant S enqueues; the chain catches up here at block cadence.
# ts per cell = ts_start + (NOW - t0), t0 = epoch of the first drained cell.
#
# args:  <swarm> <drone_id>
# ============================================================================
set -u
SWARM="${1:?swarm}"; DRONE_ID="${2:?drone_id}"
case "$SWARM" in
  alpha) MISSION_ID=1 ;;
  bravo) MISSION_ID=2 ;;
  *) echo "[drain] swarm must be alpha|bravo (got '$SWARM')" >&2; exec sleep infinity ;;
esac
UP=$(printf '%s' "$SWARM" | tr 'a-z' 'A-Z')
RPC_URL="http://convoy-madara-${SWARM}:9944/rpc/v0.8.1"
MANIFEST="/l2meta/convoy_l2_${SWARM}.env"
Q=/tmp/scan_queue; W=/tmp/scan_work; ACC=/tmp/game_cells.json; T0F=/tmp/game_t0
log(){ echo "[drain/${SWARM}/${DRONE_ID}] $*" >&2; }

# wait for the factory manifest → convoy_protocol address
CONV=""
while :; do
  [ -f "$MANIFEST" ] && CONV=$(grep "^CONVOY_PROTOCOL_ADDR_${UP}=" "$MANIFEST" 2>/dev/null | cut -d= -f2 | tr -d '[:space:]')
  [ -n "$CONV" ] && break
  sleep 3
done
log "online — convoy_protocol @ ${CONV}; I submit scans as they are enqueued (S), key stays here"

ACCT=""; TS_START=""; NONCE=""
ready() {   # mission open + my account registered + ts_start + nonce seeded (once)
  [ -n "$ACCT" ] && return 0
  a=$(starkli call "$CONV" get_drone_addr "$MISSION_ID" "$DRONE_ID" --rpc "$RPC_URL" 2>/dev/null | grep -oE '0x[0-9a-fA-F]+' | head -n1)
  z=$(printf '%s' "${a#0x}" | tr -d '0'); [ -n "$z" ] || return 1
  th=$(starkli call "$CONV" get_mission "$MISSION_ID" --rpc "$RPC_URL" 2>/dev/null | grep -oE '0x[0-9a-fA-F]+' | sed -n '12p'); [ -n "$th" ] || return 1
  n=$(starkli nonce "$a" --rpc "$RPC_URL" 2>/dev/null | grep -oE '0x[0-9a-fA-F]+|[0-9]+' | head -n1); [ -n "$n" ] || return 1
  ACCT="$a"; TS_START=$(( th )); NONCE=$(( n ))
  log "mission open — ready (ts_start=${TS_START}, start nonce=${NONCE})"
  return 0
}

while :; do
  [ -f /tmp/finalizing ] && { sleep 1; continue; }                # finalize paused me
  # pull newly enqueued scans into our private work file (atomic rename → no loss:
  # an in-flight enqueue keeps writing the renamed inode; new scans make a fresh Q)
  if [ -s "$Q" ]; then mv "$Q" "$Q.b" 2>/dev/null && { cat "$Q.b" >> "$W" 2>/dev/null; rm -f "$Q.b"; }; fi
  if [ ! -s "$W" ]; then sleep 1; continue; fi
  ready || { sleep 2; continue; }

  line=$(head -n1 "$W"); set -- $line; X="${1:-}"; Y="${2:-}"; PC="${3:-}"; NOW="${4:-}"
  if [ -z "$NOW" ]; then tail -n +2 "$W" > "$W.t" 2>/dev/null; mv "$W.t" "$W" 2>/dev/null; continue; fi
  [ -f "$T0F" ] || printf '%s' "$NOW" > "$T0F"
  T0=$(cat "$T0F"); TS=$(( TS_START + NOW - T0 ))

  log "append_scan cell x=${X} y=${Y} p=${PC} ts=${TS}  (nonce ${NONCE})"
  if starkli invoke "$CONV" append_scan "$MISSION_ID" "$DRONE_ID" 1 "$X" 1 "$Y" 1 "$PC" 1 "$TS" \
        --nonce "$NONCE" --rpc "$RPC_URL" --watch >/dev/null 2>&1; then
    python3 -I - "$ACC" "$X" "$Y" "$PC" "$TS" <<'PY'
import json, os, sys
f,x,y,p,ts=sys.argv[1],int(sys.argv[2]),int(sys.argv[3]),int(sys.argv[4]),int(sys.argv[5])
d=json.load(open(f)) if os.path.exists(f) else {"cells_x":[],"cells_y":[],"cells_p_contact":[],"cells_ts":[],"path":[]}
d["cells_x"].append(x); d["cells_y"].append(y); d["cells_p_contact"].append(p); d["cells_ts"].append(ts)
d["path"].append({"lon_e7":x,"lat_e7":y,"ts":ts})
json.dump(d, open(f,"w"))
PY
    NONCE=$(( NONCE + 1 ))
    tail -n +2 "$W" > "$W.t" 2>/dev/null; mv "$W.t" "$W" 2>/dev/null
    log "appended OK  (work queue now $(wc -l < "$W" 2>/dev/null | tr -d ' '))"
  else
    log "append failed (likely nonce lag) — re-reading chain nonce + retrying this cell"
    n=$(starkli nonce "$ACCT" --rpc "$RPC_URL" 2>/dev/null | grep -oE '0x[0-9a-fA-F]+|[0-9]+' | head -n1)
    [ -n "$n" ] && NONCE=$(( n ))
    sleep 3
  fi
done
