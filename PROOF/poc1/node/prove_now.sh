#!/bin/sh
# ============================================================================
# prove_now.sh — GAME. P-press = prove THIS swarm now, on the human's command.
# A one-shot of watch-prove.sh steps 3-4: verify the WHOLE swarm has finalized
# on L2 (get_pubkey != 0 for every drone), self-fetch the signed telemetry with
# fetch_l2_swarm.py, and drop the engine's trigger so the idle prover
# (entrypoint.sh) proves + submits to L1. No waiting loop — if the swarm isn't
# fully finalized yet, it says so and exits (press T on each drone first).
#
# args:  <swarm>    (alpha | bravo)
# ============================================================================
set -u
SWARM="${1:?need swarm}"
case "$SWARM" in
  alpha) MISSION_ID=1 ;;
  bravo) MISSION_ID=2 ;;
  *) echo "[prove-now] swarm must be alpha|bravo (got '$SWARM')" >&2; exit 2 ;;
esac
UP=$(printf '%s' "$SWARM" | tr 'a-z' 'A-Z')
RPC_URL="${RPC_URL:-http://convoy-madara-${SWARM}:9944/rpc/v0.8.1}"
MANIFEST="${MANIFEST:-/l2meta/convoy_l2_${SWARM}.env}"
FETCH="${FETCH:-/app/fetch_l2_swarm.py}"
OUTPUT="${OUTPUT:-/proofs/program_input.json}"
TRIGGER="/proofs/prove_trigger"

hex2i()    { python3 -c 'import sys;print(int(sys.argv[1],16))' "$1" 2>/dev/null; }
finalized(){ starkli call "$CONV" get_pubkey "$MISSION_ID" "$1" --rpc "$RPC_URL" 2>/dev/null | grep -oE '0x[0-9a-fA-F]+' | head -n1; }
nonzero()  { v="${1#0x}"; [ -n "$v" ] && [ -n "$(printf '%s' "$v" | tr -d '0')" ]; }

CONV=$(grep "^CONVOY_PROTOCOL_ADDR_${UP}=" "$MANIFEST" 2>/dev/null | cut -d= -f2 | tr -d '[:space:]')
[ -n "$CONV" ] || { echo "[prove-now/${SWARM}] convoy_protocol addr not in manifest" >&2; exit 1; }

# roster size = get_mission field 7
MOUT=$(starkli call "$CONV" get_mission "$MISSION_ID" --rpc "$RPC_URL" 2>/dev/null | grep -oE '0x[0-9a-fA-F]+')
NDR=$(hex2i "$(printf '%s\n' "$MOUT" | sed -n '7p')")
{ [ -n "$NDR" ] && [ "$NDR" -gt 0 ]; } || { echo "[prove-now/${SWARM}] mission not open yet" >&2; exit 1; }

# every drone finalized? (single pass, no waiting)
have=0; d=1
while [ "$d" -le "$NDR" ]; do
  pk=$(finalized "$d"); if [ -n "$pk" ] && nonzero "$pk"; then have=$((have + 1)); fi
  d=$((d + 1))
done
if [ "$have" -lt "$NDR" ]; then
  echo "[prove-now/${SWARM}] only ${have}/${NDR} drones finalized — press T on each drone before proving" >&2
  exit 1
fi

echo "[prove-now/${SWARM}] all ${NDR} finalized ✓ — fetching swarm telemetry from L2"
if python3 "$FETCH" --rpc "$RPC_URL" --contract "$CONV" --mission_id "$MISSION_ID" --n-drones "$NDR" --output "$OUTPUT"; then
  echo "$SWARM" > "$TRIGGER"
  echo "[prove-now/${SWARM}] fetched ✓ — prove+submit triggered on my engine (watch the prover log with C)"
else
  echo "[prove-now/${SWARM}] fetch FAILED — not triggering (see output above)" >&2
  exit 1
fi
