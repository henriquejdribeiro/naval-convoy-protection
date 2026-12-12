#!/bin/sh
# ============================================================================
# submit_telemetry.sh — NODE-SIDE. Runs INSIDE the drone's OWN machine
# container (convoy-machine-<swarm>-<id>, image convoy-prover-api: has
# python3 + cairo-lang + starkli). The drone does its WHOLE submit itself:
# serialises its telemetry, signs the commitment with its own key (which
# never leaves this container), and fires submit_telemetry at its swarm's
# convoy_protocol on L2. No central operator, no sibling cairo-builder — the
# orchestrator only hands over the mission context (env) + the cells JSON
# (stdin). Sits next to sign_telemetry.py, which it calls.
#
#   env:    CONV_ADDR    convoy_protocol L2 address for this swarm
#           MISSION_ID   1 (alpha) | 2 (bravo)
#           DRONE_ID     1..5
#           RPC_URL      L2 RPC the drone submits through
#           KEYSTORE     default /key/keystore.json  (the drone's own key)
#           KEYSTORE_PWD default convoy
#           GATE_TRIES   readiness-gate poll count  (default 60)
#           GATE_SLEEP   readiness-gate poll period (default 2s)
#   stdin:  the cells JSON (cells_x / cells_y / cells_p_contact / cells_ts [+ path])
# ============================================================================
set -eu

: "${CONV_ADDR:?need CONV_ADDR}"
: "${MISSION_ID:?need MISSION_ID}"
: "${DRONE_ID:?need DRONE_ID}"
: "${RPC_URL:?need RPC_URL}"
KEYSTORE="${KEYSTORE:-/key/keystore.json}"
KEYSTORE_PWD="${KEYSTORE_PWD:-convoy}"

CELLS="/tmp/cells.$$.json"
trap 'rm -f "$CELLS"' EXIT
cat > "$CELLS"            # slurp the cells JSON from stdin (read-once → file)

# 1. cells calldata: each of the 4 arrays serialised as "<n> e1 e2 … en"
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

# 2. full flight track (home→sweep→home): honest on-chain record, stored NOT proven.
#    Three arrays from the JSON 'path'; empty if the file predates the path field.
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

# 3. Route-B identity binding: sign the commitment with MY key (stays in here)
echo "[submit/${DRONE_ID}] signing telemetry commitment (key never leaves this container)..." >&2
SIG_TAIL=$(python3 /app/sign_telemetry.py \
    --cells "$CELLS" \
    --keystore "$KEYSTORE" \
    --password "$KEYSTORE_PWD" \
    --emit-calldata)
[ -n "$SIG_TAIL" ] || { echo "[submit/${DRONE_ID}] signing produced no output" >&2; exit 1; }

# 3.5 READINESS GATE: wait until THIS drone is registered on L2 before submitting.
#     open_mission (the L1→L2 l1_handler fired by script4's sendMessageToL2) is
#     consumed ASYNCHRONOUSLY by the sequencer; until it lands, submit_telemetry
#     reverts with 'mission not deployed' (lib.cairo guard 1, line 520).
#     get_drone_addr is a non-reverting view that returns 0 until open_mission
#     registers this drone (lib.cairo:475) — and that SAME call sets
#     mission_exists (lib.cairo:460). So a NONZERO address means BOTH guard 1
#     (mission deployed) AND guard 3 (caller == registered drone, line 533) will
#     pass. Each drone self-gates — no central pre-sequencing of deploy vs submit.
GATE_TRIES="${GATE_TRIES:-60}"      # ~2 min at the default 2s period
GATE_SLEEP="${GATE_SLEEP:-2}"
echo "[submit/${DRONE_ID}] waiting for mission ${MISSION_ID} to open on L2 (my registration)…" >&2
gi=0
while :; do
    # starkli prints the ContractAddress as a JSON array, e.g. ["0x06d9…"]
    # (or ["0x0"] when unset). Pull out the first 0x… token so the zero-check
    # runs on the raw felt, not the bracketed/quoted string.
    raw=$(starkli call "$CONV_ADDR" get_drone_addr "$MISSION_ID" "$DRONE_ID" \
            --rpc "$RPC_URL" 2>/dev/null | grep -oE '0x[0-9a-fA-F]+' | head -n1)
    # NONZERO iff, after dropping the 0x prefix and every '0' digit, something
    # remains. Handles 0x0 / 0x000…0 (not ready) vs 0x06d9… (ready); an empty
    # raw (call failed / reverted) is also treated as not-ready by the guard.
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

# 4. submit my own telemetry tx (param order matches lib.cairo:
#    mission_id drone_id <cells×4> <nonce H pub r s> <track×3>)
echo "[submit/${DRONE_ID}] invoking submit_telemetry on ${CONV_ADDR}" >&2
exec starkli invoke "$CONV_ADDR" submit_telemetry "$MISSION_ID" "$DRONE_ID" \
    ${CALLDATA} ${SIG_TAIL} ${TRACK_CALLDATA} \
    --rpc "$RPC_URL" --l1-gas 100000 --watch
