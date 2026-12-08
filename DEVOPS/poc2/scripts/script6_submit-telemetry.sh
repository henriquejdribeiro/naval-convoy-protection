#!/usr/bin/env bash
# =============================================================================
# script6 (PoC2) — drive the RoE kill chain on L2 as the 4 swarm nodes.
#
# Each step is a real L2 transaction fired FROM THAT NODE'S MACHINE/ACCOUNT, so
# roe_protocol's get_caller_address() identity checks are the on-chain binding:
#   1. detector    submit_track seq0  (normal contact — tracked, not hostile)
#   2. detector    submit_track seq1  (now a threat — inside excl, fast, no IFF)
#   3. leader      classify           (HOSTILE: >=min_tracks held, >=1 hostile)
#   4. interceptor engage             (commits the missile at the intercept point)
#   5. detector    assess_bda         (sound kill inside the envelope)
# After step 5 the contract has engage_authorised=1 AND threat_neutralised=1.
#
# Each node SIGNS ITS OWN RECORD AT SUBMIT TIME, in its own machine (key never
# leaves): sign_roe.py Pedersen-chains that record's fields + a fresh nonce and
# emits the "nonce sig_r sig_s" calldata tail, which goes INTO the same L2 tx
# alongside the node's STARK pubkey (nodes-roe.env). The signature + nonce are
# stored on L2 per record (track / classify / engage / bda); the prover later
# FETCHES them (script7) and roe_verify.cairo re-checks each ECDSA in-circuit.
# No prove-time signing round — nodes participate exactly once, at submit.
#
# Scenario (committed input): SIMULATOR/poc2/demo/scenarios/<name>/killchain.json
# Its geometry MUST satisfy the RoeSpec registered by script4, or the contract
# reverts (e.g. classify -> 'no hostile track').
#
# Usage:  script6_submit-telemetry.sh [scenario.json]
#
# Prereqs:
#   - procedure opened on L1 + open bridged to L2 (script4) and CONSUMED by Madara
#   - 4 node accounts minted into their machines (script3)
# =============================================================================
set -euo pipefail

REPO_ROOT="${HOST_REPO_ROOT:-$(cd "$(dirname "$0")/../../.." && pwd)}"
RPC_VERSION="0.8.1"
KEYSTORE_PWD="convoy"

SCENARIO="${1:-${REPO_ROOT}/SIMULATOR/poc2/demo/scenarios/default/killchain.json}"
[ -f "${SCENARIO}" ] || { echo "[roe] missing scenario ${SCENARIO}"; exit 1; }

MADARA_HOST="convoy-madara-roe"
RPC_URL="${MADARA_RPC_ROE:-http://${MADARA_HOST}:9944/rpc/v${RPC_VERSION}}"   # read-only (views)

L2_ENV="${REPO_ROOT}/SIMULATOR/poc2/demo/.tmp-l2/roe_l2.env"
NODES_ENV="${REPO_ROOT}/SIMULATOR/poc2/demo/.tmp-l2/nodes-roe.env"
[ -f "${L2_ENV}" ]    || { echo "[roe] missing ${L2_ENV} (run script2)"; exit 1; }
[ -f "${NODES_ENV}" ] || { echo "[roe] missing ${NODES_ENV} (run script3)"; exit 1; }

CONV=$(grep -E "^ROE_PROTOCOL_ADDR=" "${L2_ENV}" | cut -d= -f2 | tr -d ' ')
[ -z "${CONV}" ] && { echo "[roe] no ROE_PROTOCOL_ADDR in ${L2_ENV}"; exit 1; }

get_env() { grep -E "^$1=" "${NODES_ENV}" | head -1 | cut -d= -f2 | tr -d ' '; }
DET_PUB=$(get_env DETECTOR_PUBKEY)
LED_PUB=$(get_env LEADER_PUBKEY)
INT_PUB=$(get_env INTERCEPTOR_PUBKEY)
for v in DET_PUB LED_PUB INT_PUB; do
    [ -z "${!v}" ] && { echo "[roe] ${v} missing from ${NODES_ENV}"; exit 1; }
done

# ── Parse the scenario into shell vars (python in cairo-builder; no host jq) ──
eval "$(MSYS_NO_PATHCONV=1 docker run --rm -i -v "${REPO_ROOT}:/work" -w /work \
    convoy-cairo-builder python3 - "${SCENARIO#${REPO_ROOT}/}" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
t = d["tracks"]; it = d["intercept"]; b = d["bda"]
print(f'SC_PROC={d["procedure_id"]}')
print(f'T0_CX={t[0]["cx"]}'); print(f'T0_CY={t[0]["cy"]}'); print(f'T0_CL={t[0]["closing"]}')
print(f'T0_IFF={t[0]["iff"]}'); print(f'T0_TS={t[0]["ts"]}')
print(f'T1_CX={t[1]["cx"]}'); print(f'T1_CY={t[1]["cy"]}'); print(f'T1_CL={t[1]["closing"]}')
print(f'T1_IFF={t[1]["iff"]}'); print(f'T1_TS={t[1]["ts"]}')
print(f'INT_X={it["x"]}'); print(f'INT_Y={it["y"]}'); print(f'INT_TS={it["ts"]}')
print(f'BDA_X={b["x"]}'); print(f'BDA_Y={b["y"]}'); print(f'BDA_TS={b["ts"]}')
PY
)"
PROC="${PROCEDURE_ID:-${SC_PROC}}"

CALL() {  # $@ = starkli call args (contract selector args…)
    MSYS_NO_PATHCONV=1 docker run --rm --network convoy-l1 \
        -e STARKNET_RPC="${RPC_URL}" convoy-cairo-builder \
        starkli call "$@" --rpc "${RPC_URL}" 2>&1 | grep -oE '0x[0-9a-fA-F]+' | head -n1
}

# ── node-signed invoke: runs IN the node's machine, over its mTLS edge ───────
NODE_INVOKE() {  # $1=machine  $2=label ; rest = starkli invoke args (contract selector args…)
    local machine="$1" label="$2"; shift 2
    docker ps --format '{{.Names}}' | grep -qx "${machine}" \
        || { echo "[roe] machine ${machine} not running"; return 1; }
    echo "[roe] ${label}  (${machine})"
    local attempt out
    for attempt in 1 2 3 4 5; do
        if out=$(MSYS_NO_PATHCONV=1 docker exec \
            -e STARKNET_ACCOUNT=/key/account.json \
            -e STARKNET_KEYSTORE=/key/keystore.json \
            -e STARKNET_KEYSTORE_PASSWORD="${KEYSTORE_PWD}" \
            "${machine}" \
            starkli invoke "$@" --l1-gas 100000 --watch 2>&1); then
            echo "${out}" | tail -8
            return 0
        fi
        echo "${out}" | tail -8
        echo "[roe]   attempt ${attempt} failed — waiting for L2 'latest' to catch up, retrying…"
        sleep 5
    done
    echo "[roe] ${label} FAILED after retries"
    return 1
}

# ── node-side signer: runs IN the node's machine, emits "nonce r s" ──────────
SIGN() {  # $1=machine  $2=role-label ; rest = record fields (felts, in circuit order)
    local machine="$1" role="$2"; shift 2
    MSYS_NO_PATHCONV=1 docker exec -i "${machine}" \
        python3 /app/sign_roe.py --role "${role}" --fields "$*" \
            --keystore /key/keystore.json --password "${KEYSTORE_PWD}" --emit-calldata
}

echo
echo "======================================================================"
echo "  RoE kill chain — procedure ${PROC} on roe_protocol ${CONV}"
echo "======================================================================"

# ── Wait for the L1→L2 open to be consumed (detector node_addr becomes set) ──
echo "[roe] waiting for open_procedure to be consumed on L2…"
ready=0
for _ in $(seq 1 40); do
    det_on_l2=$(CALL "${CONV}" get_node_addr "${PROC}" 1 || true)
    norm=$(printf '%s' "${det_on_l2#0x}" | sed 's/^0*//')
    if [ -n "${norm}" ]; then
        ready=1; echo "[roe]   procedure live (detector @ ${det_on_l2})"; break
    fi
    sleep 3
done
[ ${ready} -eq 1 ] || { echo "[roe] open_procedure not consumed — is script4 done + Madara L1-syncing?"; exit 1; }

# ── 1 & 2: detector reports two tracks (each signed at submit) ───────────────
T0_SIG=$(SIGN convoy-machine-detector track "${T0_CX} ${T0_CY} ${T0_CL} ${T0_IFF} ${T0_TS}")
NODE_INVOKE convoy-machine-detector "1/5 submit_track seq0 (normal contact)" \
    "${CONV}" submit_track "${PROC}" 0 "${T0_CX}" "${T0_CY}" "${T0_CL}" "${T0_IFF}" "${T0_TS}" "${DET_PUB}" ${T0_SIG}
T1_SIG=$(SIGN convoy-machine-detector track "${T1_CX} ${T1_CY} ${T1_CL} ${T1_IFF} ${T1_TS}")
NODE_INVOKE convoy-machine-detector "2/5 submit_track seq1 (threat)" \
    "${CONV}" submit_track "${PROC}" 1 "${T1_CX}" "${T1_CY}" "${T1_CL}" "${T1_IFF}" "${T1_TS}" "${DET_PUB}" ${T1_SIG}

# ── 3: leader classifies HOSTILE (signs mission_id) ──────────────────────────
LED_SIG=$(SIGN convoy-machine-leader classify "${PROC}")
NODE_INVOKE convoy-machine-leader "3/5 classify (ENGAGE_AUTHORISED)" \
    "${CONV}" classify "${PROC}" "${LED_PUB}" ${LED_SIG}

# ── 4: interceptor commits the effector (signs intercept point) ──────────────
INT_SIG=$(SIGN convoy-machine-interceptor engage "${INT_X} ${INT_Y}")
NODE_INVOKE convoy-machine-interceptor "4/5 engage" \
    "${CONV}" engage "${PROC}" "${INT_X}" "${INT_Y}" "${INT_TS}" "${INT_PUB}" ${INT_SIG}

# ── 5: detector assesses BDA (signs bda point) ───────────────────────────────
BDA_SIG=$(SIGN convoy-machine-detector bda "${BDA_X} ${BDA_Y}")
NODE_INVOKE convoy-machine-detector "5/5 assess_bda (THREAT_NEUTRALISED)" \
    "${CONV}" assess_bda "${PROC}" "${BDA_X}" "${BDA_Y}" "${BDA_TS}" ${BDA_SIG}

# ── Verify the on-chain verdicts via views ───────────────────────────────────
echo
echo "[roe] kill-chain verdicts on L2:"
echo "[roe]   n_tracks          = $(CALL "${CONV}" n_tracks "${PROC}")        (expect 0x2)"
echo "[roe]   hostile_count     = $(CALL "${CONV}" hostile_count "${PROC}")   (expect 0x1)"
echo "[roe]   engage_authorised = $(CALL "${CONV}" engage_authorised "${PROC}") (expect 0x1)"
echo "[roe]   threat_neutralised= $(CALL "${CONV}" threat_neutralised "${PROC}")(expect 0x1)"
echo "[roe] DONE — procedure ${PROC} kill chain complete on L2."