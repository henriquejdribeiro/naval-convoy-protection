#!/bin/sh
# ============================================================================
# generate_telemetry.sh — NODE-SIDE REDUCER. The drone turns its OWN honest
# telemetry STREAM (the game-format sample list it carries, mounted read-only)
# into the on-chain accounting form, anchored to THIS mission's real start time,
# right before it signs. Runs inside the drone's machine container.
#
# WHAT CHANGED (sample-stream model):
#   The mounted fixture is now a pure stream of scans:
#       { drone, swarm, home, count, samples:[ {seq,t,lat_e7,lon_e7,p_contact} ] }
#   t is ABSOLUTE epoch ms. There is no cells_x/y/p/ts and no path in the file.
#   This reducer derives BOTH from the stream:
#     * cells_* (the SIGNED accounting set): every sample, in order, with
#       lon/lat SNAPPED to the swarm's 0.05°(alpha)/0.10°(bravo) grid. NOTHING
#       is dropped or de-duplicated here — the whole signed stream reaches the
#       bridge contract (the binding needs that). Out-of-strip points are
#       tolerated and SKIPPED inside the circuit, not here.
#     * path (the honest flight track, stored-not-proven): every sample's RAW
#       position, so sub-grid precision survives in the unproven record.
#   ts (both forms): ts_start + (t - t0)/1000  — t0 = the first sample's epoch,
#   so offsets stay 0-based exactly like the old timeless fixtures, then anchored
#   onto this mission's real ts_start read from L2. STAMP precedes SIGN: the
#   commitment hashes cells_ts, so the signature must cover the final timestamps.
#
# ts_start = field 11 (12th felt) of the serialised MissionSpec from get_mission,
# the same index the prover's fetch_l2_swarm uses.
#
#   env:   CONV_ADDR  MISSION_ID  RPC_URL   (+ DRONE_ID for logging)
#   args:  <in.json (sample stream)>   <out.json (cells_* + path, stamped)>
# ============================================================================
set -eu
: "${CONV_ADDR:?need CONV_ADDR}"
: "${MISSION_ID:?need MISSION_ID}"
: "${RPC_URL:?need RPC_URL}"
IN="${1:?usage: generate_telemetry.sh <in.json> <out.json>}"
OUT="${2:?usage: generate_telemetry.sh <in.json> <out.json>}"

ts_hex=$(starkli call "$CONV_ADDR" get_mission "$MISSION_ID" --rpc "$RPC_URL" 2>/dev/null \
    | grep -oE '0x[0-9a-fA-F]+' | sed -n '12p')
[ -n "$ts_hex" ] || { echo "[gen/${DRONE_ID:-?}] could not read ts_start from L2 get_mission" >&2; exit 1; }
TS_START=$(( ts_hex ))
[ "$TS_START" -gt 0 ] || { echo "[gen/${DRONE_ID:-?}] ts_start is 0 — mission not stamped on L2 yet" >&2; exit 1; }

python3 -I - "$IN" "$OUT" "$TS_START" "$MISSION_ID" <<'PY'
import json, sys
src, dst, ts0, mission = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
d = json.load(open(src))
samples = d.get("samples", [])

# accounting grid for this swarm: alpha 0.05° (500000 e7), bravo 0.10° (1000000 e7)
swarm = (d.get("swarm") or ("alpha" if mission == 1 else "bravo")).lower()
CELL = 500000 if swarm == "alpha" else 1000000

def snap(v):                       # round a positive e7 magnitude to the grid
    v = abs(int(v))
    return (v + CELL // 2) // CELL * CELL

cells_x, cells_y, cells_p, cells_ts = [], [], [], []
path = []
t0 = int(samples[0]["t"]) if samples else 0
for s in samples:
    off = (int(s["t"]) - t0) // 1000          # 0-based offset in seconds
    ts  = ts0 + off                           # anchored to this mission's start
    lon = int(s["lon_e7"]) + 1800000000   # +180° bias -> non-negative circuit frame
    lat = int(s["lat_e7"]) + 900000000    # +90° bias
    p   = int(s["p_contact"])
    # SIGNED accounting cell — snapped, every sample, in order (no drop/dedup)
    cells_x.append(snap(lon)); cells_y.append(snap(lat))
    cells_p.append(p);         cells_ts.append(ts)
    # honest track — raw position, stamped ts
    path.append({"lon_e7": lon, "lat_e7": lat, "ts": ts})  # biased frame (on-chain track, stored-not-proven)

out = {"cells_x": cells_x, "cells_y": cells_y,
       "cells_p_contact": cells_p, "cells_ts": cells_ts, "path": path}
json.dump(out, open(dst, "w"), indent=2)
PY
echo "[gen/${DRONE_ID:-?}] reduced $(python3 -I -c "import json;print(len(json.load(open('$OUT'))['cells_x']))") sample(s) → snapped cells, ts anchored to ts_start=${TS_START}" >&2
