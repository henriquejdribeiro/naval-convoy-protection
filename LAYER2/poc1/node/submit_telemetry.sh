#!/bin/sh
# ============================================================================
# submit_telemetry.sh — NODE-SIDE. Runs INSIDE the drone's OWN machine
# container (convoy-machine-<swarm>-<id>, image convoy-prover-api: has
# python3 + cairo-lang + starkli). The drone does its WHOLE submit itself.
#
# ORDER (important): read own fixture → VANISH check → GATE on L2 registration →
# STAMP the fixture's offset schedule with this mission's real ts_start (read on
# chain) → SIGN the stamped cells → SUBMIT. Stamp MUST precede sign: the
# commitment hashes cells_ts, so the signature has to cover the final timestamps.
#
# Phase 3 — the drone reads ITS OWN fixture MOUNTED read-only into this container
# from the node layer (env CELLS_SRC = /scenarios/<scenario>/<sw>_<id>.json):
# never a shared mount, never another drone's data, present from boot. The
# operator never copies or touches telemetry. stdin remains a legacy fallback
# (treated as already-absolute — not re-stamped).
#
# VANISH: a drone lost on a given mission carries a marker fixture
# ({"vanished": true}); on reading it the drone stands down (exit 0) — no gate,
# no submit. The absence of its telemetry on L2 is what makes that swarm HOLD.
#
#   env:    CONV_ADDR    convoy_protocol L2 address for this swarm
#           MISSION_ID   1 (alpha) | 2 (bravo)
#           DRONE_ID     1..5
#           RPC_URL      L2 RPC the drone submits through
#           CELLS_SRC    in-container path to my own mounted fixture;
#                        if unset/missing, fall back to reading stdin
#           KEYSTORE     default /key/keystore.json  (the drone's own key)
#           KEYSTORE_PWD default convoy
#           GATE_TRIES   readiness-gate poll count  (default 60)
#           GATE_SLEEP   readiness-gate poll period (default 2s)
# ============================================================================
set -eu

: "${CONV_ADDR:?need CONV_ADDR}"
: "${MISSION_ID:?need MISSION_ID}"
: "${DRONE_ID:?need DRONE_ID}"
: "${RPC_URL:?need RPC_URL}"
KEYSTORE="${KEYSTORE:-/key/keystore.json}"
KEYSTORE_PWD="${KEYSTORE_PWD:-convoy}"

CELLS_RAW="/tmp/cells-raw.$$.json"   # my fixture as mounted (geometry + offsets)
CELLS="/tmp/cells.$$.json"           # stamped with THIS mission's ts_start
trap 'rm -f "$CELLS_RAW" "$CELLS"' EXIT

# Read my own fixture (mounted in via CELLS_SRC), else legacy stdin.
CELLS_SRC="${CELLS_SRC:-}"
if [ -n "$CELLS_SRC" ] && [ -f "$CELLS_SRC" ]; then
    echo "[submit/${DRONE_ID}] reading my own telemetry fixture: ${CELLS_SRC}" >&2
    cp "$CELLS_SRC" "$CELLS_RAW"
    STAMP=1                           # fixture carries offsets → stamp it
else
    cat > "$CELLS_RAW"                # legacy: already-absolute cells on stdin
    STAMP=0
fi

# 0. VANISH: a lost drone's fixture declares no telemetry. Stand down cleanly —
#    nothing to gate, stamp, sign or submit; the swarm HOLDs for lack of it.
if grep -q '"vanished"[[:space:]]*:[[:space:]]*true' "$CELLS_RAW" 2>/dev/null; then
    echo "[submit/${DRONE_ID}] vanished this mission — no telemetry to submit, standing down" >&2
    exit 0
fi

# 1. READINESS GATE: wait until THIS drone is registered on L2 before anything
#    on-chain. open_mission (the L1→L2 l1_handler fired by script4's
#    sendMessageToL2) is consumed ASYNCHRONOUSLY; until it lands, submit reverts
#    'mission not deployed' (lib.cairo:520) and get_mission reverts too.
#    get_drone_addr is a non-reverting view returning 0 until open_mission
#    registers this drone (lib.cairo:475) — the SAME call that sets mission_exists
#    (lib.cairo:460) and stamps ts_start. So a NONZERO address means guard 1
#    (deployed) + guard 3 (caller) pass AND ts_start is readable. Self-gated.
GATE_TRIES="${GATE_TRIES:-60}"
GATE_SLEEP="${GATE_SLEEP:-2}"
echo "[submit/${DRONE_ID}] waiting for mission ${MISSION_ID} to open on L2 (my registration)…" >&2
gi=0
while :; do
    # starkli prints the ContractAddress as a JSON array, e.g. ["0x06d9…"] (or
    # ["0x0"] when unset). Pull the first 0x… token so the zero-check runs on
    # the raw felt, not the bracketed string.
    raw=$(starkli call "$CONV_ADDR" get_drone_addr "$MISSION_ID" "$DRONE_ID" \
            --rpc "$RPC_URL" 2>/dev/null | grep -oE '0x[0-9a-fA-F]+' | head -n1)
    # NONZERO iff, after dropping 0x and every '0' digit, something remains.
    nz=$(printf '%s' "${raw#0x}" | tr -d '0')
    if [ -n "$raw" ] && [ -n "$nz" ]; then
        echo "[submit/${DRONE_ID}] mission open — registered as ${raw}" >&2
        break
    fi
    gi=$((gi + 1))
    if [ "$gi" -ge "$GATE_TRIES" ]; then
        echo "[submit/${DRONE_ID}] TIMEOUT: mission ${MISSION_ID} not open after $((GATE_TRIES * GATE_SLEEP))s" >&2
        exit 1
    fi
    sleep "$GATE_SLEEP"
done

# 2. STAMP: anchor the fixture's offset schedule to this mission's real ts_start
#    (read from L2). Legacy stdin input is assumed absolute and passed through.
if [ "$STAMP" = 1 ]; then
    sh /app/generate_telemetry.sh "$CELLS_RAW" "$CELLS"
else
    cp "$CELLS_RAW" "$CELLS"
fi

# 3. cells calldata: each of the 4 arrays serialised as "<n> e1 e2 … en"
CALLDATA=$(python3 - "$CELLS" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
fields = ["cells_x", "cells_y", "cells_p_contact", "cells_ts"]
n = len(d[fields[0]])
for f in fields:
    assert len(d[f]) == n, f"array length mismatch on {f}: {len(d[f])} vs {n}"
parts = []
for f in fields:
    parts.append(str(n))
    parts.extend(str(x) for x in d[f])
print(" ".join(parts))
PY
)

# 4. full flight track (home→sweep→home): honest on-chain record, stored NOT proven.
TRACK_CALLDATA=$(python3 - "$CELLS" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
path = d.get("path", [])
tx  = [str(p["lon_e7"]) for p in path]
ty  = [str(p["lat_e7"]) for p in path]
tts = [str(p["ts"])     for p in path]
m = len(tx)
print(" ".join([str(m)] + tx + [str(m)] + ty + [str(m)] + tts))
PY
)

# 5. Route-B identity binding: sign the STAMPED commitment with MY key (stays here)
echo "[submit/${DRONE_ID}] signing telemetry commitment (key never leaves this container)..." >&2
SIG_TAIL=$(python3 /app/sign_telemetry.py \
    --cells "$CELLS" \
    --keystore "$KEYSTORE" \
    --password "$KEYSTORE_PWD" \
    --emit-calldata)
[ -n "$SIG_TAIL" ] || { echo "[submit/${DRONE_ID}] signing produced no output" >&2; exit 1; }

# 6. submit my own telemetry tx (param order matches lib.cairo:
#    mission_id drone_id <cells×4> <nonce H pub r s> <track×3>)
echo "[submit/${DRONE_ID}] invoking submit_telemetry on ${CONV_ADDR}" >&2
exec starkli invoke "$CONV_ADDR" submit_telemetry "$MISSION_ID" "$DRONE_ID" \
    ${CALLDATA} ${SIG_TAIL} ${TRACK_CALLDATA} \
    --rpc "$RPC_URL" --l1-gas 100000 --watch
