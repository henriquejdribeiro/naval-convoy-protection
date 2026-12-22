#!/bin/sh
# =============================================================================
# set-mission-config.sh — L1 FACTORY action: pin one mission's provisioning.
#
# Runs INSIDE convoy-deploy-l1 (foundry + the factory owner key at /key/pk),
# the SAME actor that deployed Registry + Verifier. These are owner writes to
# those same contracts, so they belong here — not in a throwaway host foundry
# container, and not in a new actor. One exec per swarm; script4 triggers it.
#
#   Registry.setConvoyProtocolL2(mid, convAddr)   bind L1 mission -> L2 contract
#   Verifier.setDronePubkey(mid, i, pub) x5       authorise drone identities
#   Verifier.setSwarmProgram(mid, progHash)       pin the swarm's Cairo program
#
# Env (passed by script4 via `docker exec -e`):
#   L1_RPC         owner path  (default http://convoy-tls-devops:18545, mTLS)
#   REGISTRY_ADDR  Registry
#   VERIFIER_ADDR  Verifier
#   MID            mission id (1=alpha, 2=bravo)
#   CONV_ADDR      convoy_protocol L2 address for this swarm
#   PUBKEY_1..5    the 5 drones' STARK-curve public keys
#   PROG_HASH      0x-padded program hash of safe_area_verify_<swarm>.cairo
# =============================================================================
set -e

[ -s /owner-key/pk ] || { echo "[config] owner key volume empty — run script1 first" >&2; exit 1; }
PK=$(cat /owner-key/pk)
: "${L1_RPC:=http://convoy-tls-devops:18545}"
: "${REGISTRY_ADDR:?need REGISTRY_ADDR}"
: "${VERIFIER_ADDR:?need VERIFIER_ADDR}"
: "${MID:?need MID}"
: "${CONV_ADDR:?need CONV_ADDR}"
: "${PROG_HASH:?need PROG_HASH}"

owner_send() { cast send "$@" --rpc-url "$L1_RPC" --private-key "$PK" --legacy >/dev/null; }

echo "[config/${MID}] Registry.setConvoyProtocolL2(${MID}, ${CONV_ADDR})"
owner_send "$REGISTRY_ADDR" "setConvoyProtocolL2(uint256,uint256)" "$MID" "$CONV_ADDR"

i=1
while [ "$i" -le 5 ]; do
    eval pub=\$PUBKEY_$i
    [ -n "$pub" ] || { echo "[config/${MID}] missing PUBKEY_$i" >&2; exit 1; }
    echo "[config/${MID}] Verifier.setDronePubkey(${MID}, ${i}, ${pub})"
    owner_send "$VERIFIER_ADDR" "setDronePubkey(uint256,uint8,uint256)" "$MID" "$i" "$pub"
    i=$((i + 1))
done

echo "[config/${MID}] Verifier.setSwarmProgram(${MID}, ${PROG_HASH})"
owner_send "$VERIFIER_ADDR" "setSwarmProgram(uint256,bytes32)" "$MID" "$PROG_HASH"

echo "[config/${MID}] OK — L2 binding + 5 drone pubkeys + program hash pinned on L1"
