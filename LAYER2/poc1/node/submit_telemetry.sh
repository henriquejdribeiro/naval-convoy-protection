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
        ACCT="$raw"                   # this drone's account addr = the submit caller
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
# Split the drone's cells into SCAN-TICKS of TICK_CELLS each (telemetry-like):
# the drone sends many append_scan calls instead of one big submit. Each tick
# line = "<k> cx… <k> cy… <k> cp… <k> cts…" (one append_scan's calldata).
TICK_CELLS="${TICK_CELLS:-4}"
TICKS_FILE="/tmp/ticks.$$.txt"
trap 'rm -f "$CELLS_RAW" "$CELLS" "$TICKS_FILE"' EXIT
python3 - "$CELLS" "$TICK_CELLS" > "$TICKS_FILE" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
tick = max(1, int(sys.argv[2]))
fields = ["cells_x", "cells_y", "cells_p_contact", "cells_ts"]
n = len(d[fields[0]])
for f in fields:
    assert len(d[f]) == n, f"array length mismatch on {f}: {len(d[f])} vs {n}"
i = 0
while i < n:
    j = min(i + tick, n)
    k = j - i
    parts = []
    for f in fields:
        parts.append(str(k))
        parts.extend(str(x) for x in d[f][i:j])
    print(" ".join(parts))
    i = j
PY
NTICKS=$(wc -l < "$TICKS_FILE" | tr -d ' ')
echo "[submit/${DRONE_ID}] telemetry split into ${NTICKS} scan-tick(s) of up to ${TICK_CELLS} cells" >&2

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

# 6. SUBMIT: stream the ticks via append_scan, then close with finalize_telemetry.
#    Each append_scan carries only a cell batch — identity-checked per tick (the
#    tx is signed by this drone's account), no L1 gas needed.
#
#    EXPLICIT NONCE + COMMIT-LAG RETRY: we fire many invokes back-to-back from ONE
#    account. Read the base nonce ONCE and pass --nonce base+i so starkli never
#    re-fetches a stale value. starkli's --watch returns on PRE-confirmation, but
#    Madara commits that nonce bump a block later — so the next tick's validation
#    can read an account nonce that still lags ('Invalid transaction nonce …
#    Account nonce: N; got: N+1'). The nonce we send is always correct; we just
#    retry the same call until the committed state catches up and accepts it.
BASE_NONCE=$(starkli nonce "$ACCT" --rpc "$RPC_URL" 2>/dev/null | grep -oE '0x[0-9a-fA-F]+|[0-9]+' | head -n1)
: "${BASE_NONCE:?could not read account nonce for ${ACCT}}"
BASE_NONCE=$(( BASE_NONCE ))          # normalise 0x… or decimal → decimal
echo "[submit/${DRONE_ID}] base nonce ${BASE_NONCE} → ${NTICKS} append(s) + 1 finalize" >&2

# invoke the contract at an EXACT nonce, retrying while the committed chain state
# still lags behind that nonce (pre-confirmed but not yet committed).
NONCE_TRIES="${NONCE_TRIES:-20}"
NONCE_SLEEP="${NONCE_SLEEP:-3}"
invoke_at_nonce() {
    _n="$1"; shift
    _t=0
    while :; do
        if starkli invoke "$@" --nonce "$_n" --rpc "$RPC_URL" --watch; then
            return 0
        fi
        _t=$((_t + 1))
        if [ "$_t" -ge "$NONCE_TRIES" ]; then
            echo "[submit/${DRONE_ID}] nonce ${_n} still rejected after ${_t} tries — giving up" >&2
            return 1
        fi
        echo "[submit/${DRONE_ID}] nonce ${_n} not yet accepted (chain commit lagging) — retry ${_t}/${NONCE_TRIES} in ${NONCE_SLEEP}s" >&2
        sleep "$NONCE_SLEEP"
    done
}

tn=0
while IFS= read -r tick; do
    [ -n "$tick" ] || continue
    echo "[submit/${DRONE_ID}] append_scan tick $((tn + 1))/${NTICKS}  (nonce $((BASE_NONCE + tn)))" >&2
    invoke_at_nonce "$((BASE_NONCE + tn))" "$CONV_ADDR" append_scan "$MISSION_ID" "$DRONE_ID" ${tick}
    tn=$((tn + 1))
done < "$TICKS_FILE"

# finalize_telemetry: the ONE signature over the full accumulated set + the
# track (param order matches lib.cairo: mission drone <nonce H pub r s> <track×3>).
# No send_message_to_l1 here — it only emits an L2 event — so no L1-gas reservation
# is needed; starkli estimates the resource bounds like the append ticks above.
echo "[submit/${DRONE_ID}] finalize_telemetry — 1 signature over ${NTICKS} tick(s) on ${CONV_ADDR}  (nonce $((BASE_NONCE + NTICKS)))" >&2
invoke_at_nonce "$((BASE_NONCE + NTICKS))" "$CONV_ADDR" finalize_telemetry "$MISSION_ID" "$DRONE_ID" \
    ${SIG_TAIL} ${TRACK_CALLDATA}
echo "[submit/${DRONE_ID}] submitted ✓ — ${NTICKS} scan-tick(s) + finalize on L2, mission done for me" >&2
