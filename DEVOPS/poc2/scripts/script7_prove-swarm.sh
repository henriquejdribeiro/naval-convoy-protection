#!/usr/bin/env bash
# =============================================================================
# script7 (PoC2) — prove the RoE kill chain + submit the verdict to L1.
#
# The leader's prover (convoy-prover-api-roe) fetches the kill-chain records from
# L2; each of the 3 signing nodes attests the swarm commitment IN ITS OWN MACHINE
# (key never leaves); the leader assembles program_input.json, proves
# roe_verify.cairo with Stone, and the coalition-3 relay submits the proof to
# RoeVerifier.registerRoeProof (phases 1-4b) — flipping neutralised on L1.
#
# Run AFTER script6 (kill chain settled on L2). Usage: script7_prove-swarm.sh
# =============================================================================
set -euo pipefail

REPO_ROOT="${HOST_REPO_ROOT:-$(cd "$(dirname "$0")/../../.." && pwd)}"
RPC_VERSION="0.8.1"
KEYSTORE_PWD="convoy"
PROCEDURE_ID="${PROCEDURE_ID:-1}"

PROVER="convoy-prover-api-roe"
MADARA_HOST="convoy-madara-roe"
RPC_URL="${MADARA_RPC_ROE:-http://${MADARA_HOST}:9944/rpc/v${RPC_VERSION}}"
L2_ENV="${REPO_ROOT}/SIMULATOR/poc2/demo/.tmp-l2/roe_l2.env"

docker ps --format '{{.Names}}' | grep -qx "${PROVER}" \
    || { echo "[prove] prover ${PROVER} not running"; exit 1; }
[ -f "${L2_ENV}" ] || { echo "[prove] missing ${L2_ENV} (run script2)"; exit 1; }
CONV=$(grep -E "^ROE_PROTOCOL_ADDR=" "${L2_ENV}" | cut -d= -f2 | tr -d ' ')
[ -z "${CONV}" ] && { echo "[prove] no ROE_PROTOCOL_ADDR in ${L2_ENV}"; exit 1; }

# ── 1. fetch the kill-chain records from L2 → base program_input.json ────────
echo "[prove] fetch RoE kill-chain records from L2 (${CONV})"
MSYS_NO_PATHCONV=1 docker exec "${PROVER}" python3 /app/fetch_l2_swarm.py \
    --rpc "${RPC_URL}" --contract "${CONV}" \
    --procedure_id "${PROCEDURE_ID}" \
    --output /proofs/program_input.json

# ── 2. signing round: each node attests the swarm commitment in its machine ──
echo "[prove] signing round (keys never leave the node machines)"
BASE=$(MSYS_NO_PATHCONV=1 docker exec "${PROVER}" cat /proofs/program_input.json)
sign_role() {  # $1 machine  $2 role
    docker ps --format '{{.Names}}' | grep -qx "$1" || { echo "[prove] machine $1 not running" >&2; return 1; }
    printf '%s' "${BASE}" | MSYS_NO_PATHCONV=1 docker exec -i "$1" \
        python3 /app/sign_roe.py --role "$2" --input /dev/stdin \
            --keystore /key/keystore.json --password "${KEYSTORE_PWD}"
}
DET_JSON=$(sign_role convoy-machine-detector    detector)
LED_JSON=$(sign_role convoy-machine-leader      leader)
INT_JSON=$(sign_role convoy-machine-interceptor interceptor)
for v in DET_JSON LED_JSON INT_JSON; do
    [ -z "${!v}" ] && { echo "[prove] ${v} empty — signing failed"; exit 1; }
done

# ── 3. merge the three attestations into program_input.json (in the prover) ──
echo "[prove] merging attestations into program_input.json"
MSYS_NO_PATHCONV=1 docker exec -i "${PROVER}" python3 - "${DET_JSON}" "${LED_JSON}" "${INT_JSON}" <<'PY'
import json, sys
pi = json.load(open('/proofs/program_input.json'))
for a in sys.argv[1:4]:
    pi.update(json.loads(a))
json.dump(pi, open('/proofs/program_input.json', 'w'), indent=2)
need = ['det_sig_r', 'leader_sig_r', 'int_sig_r', 'det_pubkey', 'leader_pubkey', 'int_pubkey']
missing = [k for k in need if k not in pi]
if missing:
    raise SystemExit(f"[prove] program_input missing {missing}")
print("[prove] program_input.json complete (tracks + bda + intercept + 3 signatures)")
PY

# ── 4. trigger prove + submit (entrypoint watch loop) ────────────────────────
echo "[prove] trigger Stone proof + RoeVerifier.registerRoeProof on ${PROVER}"
MSYS_NO_PATHCONV=1 docker exec "${PROVER}" sh -c "echo roe > /proofs/prove_trigger"
echo "[prove] proving started — follow it with:   docker logs -f ${PROVER}"