#!/bin/sh
# ============================================================================
# generate_telemetry.sh — NODE-SIDE. The drone stamps its OWN static telemetry
# fixture with the REAL mission start time it reads on-chain, so the committed
# cells.json stays TIMELESS (geometry + an offset schedule, baseline ts_start=0)
# and the drone itself anchors every timestamp to THIS mission before signing.
#
# This is the node-side successor to the time-portion of script5: script5 now
# produces the geometry+offsets ONCE (TS_START=0); the per-mission time is added
# here, by the drone, from what it observes on L2 — no central timestamp inject.
#
# Reads ts_start from the L2 MissionSpec: get_mission returns the spec as 12
# serialised felts and ts_start is field 11 (the 12th felt) — the same index the
# prover's fetch_l2_swarm uses (spec[11]). Shifts every cells_ts and every
# path[].ts by +ts_start. Runs inside the drone's machine container (python3 +
# starkli present). Called by submit_telemetry.sh AFTER the readiness gate, so
# the mission is guaranteed open (get_mission will not revert).
#
#   env:   CONV_ADDR  MISSION_ID  RPC_URL   (+ DRONE_ID for logging)
#   args:  <in.json (static fixture, offsets)>   <out.json (stamped, absolute)>
# ============================================================================
set -eu
: "${CONV_ADDR:?need CONV_ADDR}"
: "${MISSION_ID:?need MISSION_ID}"
: "${RPC_URL:?need RPC_URL}"
IN="${1:?usage: generate_telemetry.sh <in.json> <out.json>}"
OUT="${2:?usage: generate_telemetry.sh <in.json> <out.json>}"

# ts_start = the 12th felt of the serialised MissionSpec (field index 11).
# starkli prints a JSON array of 0x felts; grep pulls them out one per line.
ts_hex=$(starkli call "$CONV_ADDR" get_mission "$MISSION_ID" --rpc "$RPC_URL" 2>/dev/null \
    | grep -oE '0x[0-9a-fA-F]+' | sed -n '12p')
[ -n "$ts_hex" ] || { echo "[gen/${DRONE_ID:-?}] could not read ts_start from L2 get_mission" >&2; exit 1; }
TS_START=$(( ts_hex ))     # 0x… → decimal (POSIX arithmetic handles the 0x prefix)
[ "$TS_START" -gt 0 ] || { echo "[gen/${DRONE_ID:-?}] ts_start is 0 — mission not stamped on L2 yet" >&2; exit 1; }

python3 - "$IN" "$OUT" "$TS_START" <<'PY'
import json, sys
src, dst, ts0 = sys.argv[1], sys.argv[2], int(sys.argv[3])
d = json.load(open(src))
# Anchor the fixture's offset schedule onto this mission's real start time.
d["cells_ts"] = [int(t) + ts0 for t in d["cells_ts"]]
for p in d.get("path", []):
    p["ts"] = int(p["ts"]) + ts0
json.dump(d, open(dst, "w"), indent=2)
PY
echo "[gen/${DRONE_ID:-?}] stamped telemetry with ts_start=${TS_START} (fixture offsets → mission time)" >&2
