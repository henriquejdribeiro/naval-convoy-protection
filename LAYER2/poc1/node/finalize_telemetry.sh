#!/bin/sh
# ============================================================================
# finalize_telemetry.sh — GAME. T-press = finalize: the drone signs ONE
# commitment over everything it appended this mission (via S) and closes its
# telemetry on L2 — the same finalize_telemetry the autonomous submit does, but
# over the human-flown /tmp/game_cells.json instead of the fixture. The prover
# then fetches all 5 drones and proves the swarm.
#
# args:  <swarm> <drone_id>
# ============================================================================
set -eu
SWARM="${1:?swarm}"; DRONE_ID="${2:?drone_id}"
case "$SWARM" in
  alpha) MISSION_ID=1 ;;
  bravo) MISSION_ID=2 ;;
  *) echo "[finalize] swarm must be alpha|bravo (got '$SWARM')" >&2; exit 2 ;;
esac
UP=$(printf '%s' "$SWARM" | tr 'a-z' 'A-Z')
RPC_URL="http://convoy-madara-${SWARM}:9944/rpc/v0.8.1"
MANIFEST="/l2meta/convoy_l2_${SWARM}.env"
KEYSTORE=/key/keystore.json; KEYSTORE_PWD=convoy
ACC=/tmp/game_cells.json
CONV_ADDR=$(grep "^CONVOY_PROTOCOL_ADDR_${UP}=" "$MANIFEST" 2>/dev/null | cut -d= -f2 | tr -d '[:space:]')
[ -n "$CONV_ADDR" ] || { echo "[finalize/${SWARM}/${DRONE_ID}] convoy addr not in manifest" >&2; exit 1; }

# wait for the background drainer to submit every queued scan (so game_cells.json
# equals the on-chain set), then pause it so our finalize nonce can't race it.
Q=/tmp/scan_queue; W=/tmp/scan_work; tries=0
echo "[finalize/${SWARM}/${DRONE_ID}] waiting for the scan drainer to catch up…" >&2
while [ -s "$Q" ] || [ -s "$W" ]; do
    tries=$((tries + 1)); [ "$tries" -gt 900 ] && { echo "[finalize/${SWARM}/${DRONE_ID}] queue not draining — abort" >&2; exit 1; }
    sleep 2
done
: > /tmp/finalizing      # pause the drainer from grabbing new scans
sleep 2                  # let any in-flight submit settle

[ -f "$ACC" ] || { echo "[finalize/${SWARM}/${DRONE_ID}] no scans yet — press S to scan first" >&2; exit 1; }
N=$(python3 -I -c "import json;print(len(json.load(open('$ACC'))['cells_x']))")
[ "$N" -gt 0 ] || { echo "[finalize/${SWARM}/${DRONE_ID}] zero cells — scan first" >&2; exit 1; }

ACCT=$(starkli call "$CONV_ADDR" get_drone_addr "$MISSION_ID" "$DRONE_ID" --rpc "$RPC_URL" 2>/dev/null | grep -oE '0x[0-9a-fA-F]+' | head -n1)
nz=$(printf '%s' "${ACCT#0x}" | tr -d '0')
[ -n "$nz" ] || { echo "[finalize/${SWARM}/${DRONE_ID}] mission not open — nothing to finalize" >&2; exit 1; }

echo "[finalize/${SWARM}/${DRONE_ID}] signing commitment over ${N} scan(s) (key stays in this container)…"
SIG_TAIL=$(python3 /app/sign_telemetry.py --cells "$ACC" --keystore "$KEYSTORE" --password "$KEYSTORE_PWD" --emit-calldata)
[ -n "$SIG_TAIL" ] || { echo "[finalize/${SWARM}/${DRONE_ID}] signing produced no output" >&2; exit 1; }

# honest flight track (the appended cells, raw-as-stored) → finalize calldata tail
TRACK=$(python3 -I - "$ACC" <<'PY'
import json, sys
d = json.load(open(sys.argv[1])); path = d.get("path", [])
tx = [str(p["lon_e7"]) for p in path]; ty = [str(p["lat_e7"]) for p in path]; tts = [str(p["ts"]) for p in path]
m = len(tx)
print(" ".join([str(m)] + tx + [str(m)] + ty + [str(m)] + tts))
PY
)

NONCE=$(starkli nonce "$ACCT" --rpc "$RPC_URL" 2>/dev/null | grep -oE '0x[0-9a-fA-F]+|[0-9]+' | head -n1)
[ -n "$NONCE" ] || { echo "[finalize/${SWARM}/${DRONE_ID}] could not read nonce" >&2; exit 1; }
NONCE=$(( NONCE ))
echo "[finalize/${SWARM}/${DRONE_ID}] finalize_telemetry — 1 signature over ${N} tick(s)  (nonce ${NONCE})"
starkli invoke "$CONV_ADDR" finalize_telemetry "$MISSION_ID" "$DRONE_ID" ${SIG_TAIL} ${TRACK} \
    --nonce "$NONCE" --rpc "$RPC_URL" --watch
echo "[finalize/${SWARM}/${DRONE_ID}] finalized ✓ — telemetry closed + verdict recorded on L2"
