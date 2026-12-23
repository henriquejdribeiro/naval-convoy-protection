#!/bin/sh
# ============================================================================
# watch-prove.sh — NODE-SIDE boot watcher for ONE swarm prover
# (convoy-prover-api-<swarm>). Runs ALONGSIDE the prover engine (entrypoint.sh,
# which idles on /proofs/prove_trigger): this watcher senses when its swarm has
# fully reported on L2, self-fetches the swarm telemetry, and drops the engine's
# trigger — so the prover proves + submits on its OWN initiative, no orchestrator
# exec. The mirror of the drones' watch-submit.sh and the commander's
# watch-advance.sh.
#
# COMPLETION RULE:
#   • prove when ALL n_drones (get_mission field 6) have FINALIZED on L2
#     (get_pubkey != 0). Telemetry now arrives as many append_scan ticks
#     followed by ONE finalize_telemetry; only finalize writes the pubkey +
#     signature, so get_pubkey is the true "done submitting" edge. (Gating on
#     get_n_cells would fire on the first append_scan, before the signature
#     exists, and the fetch would read pubkey/sig = 0 and fail.) Covers
#     area-safe / bravo-detection / alpha-noncoverage — every drone finalizes,
#     even with partial or bad coverage (the STARK, not this gate, judges it).
#   • if the mission WINDOW deadline (ts_start + time_window) passes while still
#     incomplete (a drone never finalized — e.g. vanish), DECLINE: no fetch, no
#     trigger → no proof → the swarm gets no L1 verdict → the convoy HOLDs.
#     Honest, and needs no partial-swarm fetch.
#
# env (from compose):  SWARM = alpha | bravo
#   RPC_URL   default http://convoy-madara-<swarm>:9944/rpc/v0.8.1 (its L2 node)
#   MANIFEST  default /l2meta/convoy_l2_<swarm>.env (factory-published addr)
#   FETCH     default /app/fetch_l2_swarm.py
#   OUTPUT    default /proofs/program_input.json
#   POLL      poll period, seconds (default 4)
# ============================================================================
set -u

SWARM="${SWARM:?need SWARM}"
case "$SWARM" in
    alpha) MISSION_ID=1 ;;
    bravo) MISSION_ID=2 ;;
    *) echo "[prove-watch] SWARM must be alpha|bravo (got '$SWARM')" >&2; exit 0 ;;
esac
UP=$(printf '%s' "$SWARM" | tr 'a-z' 'A-Z')
RPC_URL="${RPC_URL:-http://convoy-madara-${SWARM}:9944/rpc/v0.8.1}"
MANIFEST="${MANIFEST:-/l2meta/convoy_l2_${SWARM}.env}"
FETCH="${FETCH:-/app/fetch_l2_swarm.py}"
OUTPUT="${OUTPUT:-/proofs/program_input.json}"
POLL="${POLL:-4}"
TRIGGER="/proofs/prove_trigger"

log()   { echo "[prove-watch/${SWARM}] $*" >&2; }
hex2i() { python3 -c 'import sys;print(int(sys.argv[1],16))' "$1" 2>/dev/null; }
# first 0x token of get_pubkey(mid,did), or empty. The pubkey is written ONLY
# by finalize_telemetry, so nonzero == "this drone has finalized" (signature on
# L2) — not merely "has appended a scan tick".
finalized() { starkli call "$CONV" get_pubkey "$MISSION_ID" "$1" --rpc "$RPC_URL" 2>/dev/null \
             | grep -oE '0x[0-9a-fA-F]+' | head -n1; }
nonzero() { v="${1#0x}"; [ -n "$v" ] && [ -n "$(printf '%s' "$v" | tr -d '0')" ]; }

# GAME MODE: held — the human triggers prove on demand with P (prove_now.sh).
if [ "${CONVOY_GAME_MODE:-0}" = "1" ]; then
    log "GAME MODE — held; press P in the 3D world to prove this swarm"
    exec sleep infinity
fi

log "prover online — I prove my own swarm once it has fully reported on L2 (${RPC_URL})"

# 1. mission brief: convoy_protocol address (factory-published manifest).
log "reading mission brief for convoy_protocol address (${MANIFEST})…"
CONV=""
while :; do
    if [ -f "$MANIFEST" ]; then
        CONV=$(grep "^CONVOY_PROTOCOL_ADDR_${UP}=" "$MANIFEST" 2>/dev/null | cut -d= -f2 | tr -d '[:space:]')
        [ -n "$CONV" ] && break
    fi
    sleep "$POLL"
done
log "convoy_protocol @ ${CONV}"

# 2. wait for the mission to open (get_mission readable), read roster + deadline.
#    MissionSpec felts (1-based tokens): 7=n_drones 11=time_window 12=ts_start
log "waiting for mission ${MISSION_ID} to open on L2…"
NDR=""; DEADLINE=""
while :; do
    MOUT=$(starkli call "$CONV" get_mission "$MISSION_ID" --rpc "$RPC_URL" 2>/dev/null \
             | grep -oE '0x[0-9a-fA-F]+')
    if [ -n "$MOUT" ]; then
        n=$(printf '%s\n' "$MOUT" | sed -n '7p')
        tw=$(printf '%s\n' "$MOUT" | sed -n '11p')
        ts=$(printf '%s\n' "$MOUT" | sed -n '12p')
        if [ -n "$n" ] && [ -n "$tw" ] && [ -n "$ts" ]; then
            NDR=$(hex2i "$n"); TWI=$(hex2i "$tw"); TSI=$(hex2i "$ts")
            if [ -n "$NDR" ] && [ -n "$TWI" ] && [ -n "$TSI" ] && [ "$NDR" -gt 0 ]; then
                DEADLINE=$((TSI + TWI)); break
            fi
        fi
    fi
    sleep "$POLL"
done
log "mission open — roster=${NDR} drones; window closes at ts=${DEADLINE} (ts_start+window)"

# 3. poll until the WHOLE swarm has FINALIZED, or the window deadline passes.
while :; do
    have=0; d=1
    while [ "$d" -le "$NDR" ]; do
        pk=$(finalized "$d")
        if [ -n "$pk" ] && nonzero "$pk"; then have=$((have + 1)); fi
        d=$((d + 1))
    done
    if [ "$have" -ge "$NDR" ]; then
        log "all ${NDR} drones finalized ✓ — fetching swarm telemetry"
        break
    fi
    now=$(date +%s)
    if [ "$now" -ge "$DEADLINE" ]; then
        log "window closed with only ${have}/${NDR} drones finalized — DECLINING to prove; swarm HOLDs (no verdict)"
        exit 0
    fi
    log "waiting: ${have}/${NDR} finalized (deadline in $((DEADLINE - now))s)"
    sleep "$POLL"
done

# 4. self-fetch the swarm's signed telemetry, then hand the engine its trigger.
if python3 "$FETCH" --rpc "$RPC_URL" --contract "$CONV" \
        --mission_id "$MISSION_ID" --n-drones "$NDR" --output "$OUTPUT"; then
    log "fetched → triggering prove+submit on my own engine"
    echo "$SWARM" > "$TRIGGER"
else
    log "fetch FAILED — not triggering (see output above)"
fi
exit 0
