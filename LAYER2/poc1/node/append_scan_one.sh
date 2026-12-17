#!/bin/sh
# ============================================================================
# append_scan_one.sh — GAME. One S-press in the 3D world = ONE real append_scan
# on L2, from THIS drone's own container. The human flies + scans; each scan is
# a genuine telemetry tick (no fixture — the drone's watch-submit is HELD in
# game mode). Snaps the raw position to the accounting grid, stamps ts
# (ts_start + wall-clock seconds since my first scan), appends the cell to L2
# AND to /tmp/game_cells.json so finalize signs the identical set. Auth
# (keystore/account) comes from the container's STARKNET_* env, like the
# autonomous path.
#
# args:  <swarm> <drone_id> <lon_e7_raw> <lat_e7_raw> <p_contact>
# ============================================================================
set -eu
SWARM="${1:?swarm}"; DRONE_ID="${2:?drone_id}"; XR="${3:?lon_e7}"; YR="${4:?lat_e7}"; PC="${5:?p_contact}"
case "$SWARM" in
  alpha) MISSION_ID=1; CELL=500000 ;;
  bravo) MISSION_ID=2; CELL=1000000 ;;
  *) echo "[scan] swarm must be alpha|bravo (got '$SWARM')" >&2; exit 2 ;;
esac
UP=$(printf '%s' "$SWARM" | tr 'a-z' 'A-Z')
RPC_URL="http://convoy-madara-${SWARM}:9944/rpc/v0.8.1"
MANIFEST="/l2meta/convoy_l2_${SWARM}.env"
CONV_ADDR=$(grep "^CONVOY_PROTOCOL_ADDR_${UP}=" "$MANIFEST" 2>/dev/null | cut -d= -f2 | tr -d '[:space:]')
[ -n "$CONV_ADDR" ] || { echo "[scan/${SWARM}/${DRONE_ID}] convoy_protocol addr not in manifest yet" >&2; exit 1; }

# GATE: the mission must be OPEN (I'm registered) before any append.
ACCT=$(starkli call "$CONV_ADDR" get_drone_addr "$MISSION_ID" "$DRONE_ID" --rpc "$RPC_URL" 2>/dev/null | grep -oE '0x[0-9a-fA-F]+' | head -n1)
nz=$(printf '%s' "${ACCT#0x}" | tr -d '0')
[ -n "$nz" ] || { echo "[scan/${SWARM}/${DRONE_ID}] mission not open yet — open the mission first" >&2; exit 1; }

# ts = ts_start (field 11 of MissionSpec) + wall-clock seconds since my first scan.
ts_hex=$(starkli call "$CONV_ADDR" get_mission "$MISSION_ID" --rpc "$RPC_URL" 2>/dev/null | grep -oE '0x[0-9a-fA-F]+' | sed -n '12p')
[ -n "$ts_hex" ] || { echo "[scan/${SWARM}/${DRONE_ID}] could not read ts_start" >&2; exit 1; }
TS_START=$(( ts_hex ))
NOW=$(date +%s); T0F=/tmp/game_t0
[ -f "$T0F" ] || printf '%s' "$NOW" > "$T0F"
T0=$(cat "$T0F"); TS=$(( TS_START + NOW - T0 ))

# Snap the raw e7 position to the accounting grid (positive magnitudes).
X=$(( (XR + CELL / 2) / CELL * CELL ))
Y=$(( (YR + CELL / 2) / CELL * CELL ))

# Accumulate locally so finalize signs EXACTLY what is on-chain (same order).
ACC=/tmp/game_cells.json
N=$(python3 -I - "$ACC" "$X" "$Y" "$PC" "$TS" <<'PY'
import json, os, sys
f, x, y, p, ts = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4]), int(sys.argv[5])
d = json.load(open(f)) if os.path.exists(f) else {"cells_x": [], "cells_y": [], "cells_p_contact": [], "cells_ts": [], "path": []}
d["cells_x"].append(x); d["cells_y"].append(y); d["cells_p_contact"].append(p); d["cells_ts"].append(ts)
d["path"].append({"lon_e7": x, "lat_e7": y, "ts": ts})
json.dump(d, open(f, "w"))
print(len(d["cells_x"]))
PY
)

# One append_scan tick (ONE cell): each array is "<len> e0" → "1 X 1 Y 1 PC 1 TS".
NONCE=$(starkli nonce "$ACCT" --rpc "$RPC_URL" 2>/dev/null | grep -oE '0x[0-9a-fA-F]+|[0-9]+' | head -n1)
[ -n "$NONCE" ] || { echo "[scan/${SWARM}/${DRONE_ID}] could not read nonce" >&2; exit 1; }
NONCE=$(( NONCE ))
echo "[scan/${SWARM}/${DRONE_ID}] append_scan #${N}  cell x=${X} y=${Y} p=${PC} ts=${TS}  (nonce ${NONCE})"
starkli invoke "$CONV_ADDR" append_scan "$MISSION_ID" "$DRONE_ID" 1 "$X" 1 "$Y" 1 "$PC" 1 "$TS" \
    --nonce "$NONCE" --rpc "$RPC_URL" --watch
echo "[scan/${SWARM}/${DRONE_ID}] appended ✓ — ${N} scan-tick(s) on L2 so far"
