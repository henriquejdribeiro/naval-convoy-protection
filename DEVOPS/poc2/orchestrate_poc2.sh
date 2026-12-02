#!/usr/bin/env bash
# =============================================================================
# orchestrate_poc2.sh — runs INSIDE convoy-devops (started by poc2 script0).
#
# Executes the full RoE force-protection PoC in order, calling the mission
# scripts in DEVOPS/poc2/scripts/. Single swarm, ONE procedure, no time window:
#   detect (×2) → classify → engage → assess_bda  ⇒  STARK proof  ⇒  commander advance.
# You never run this directly on the host; the devops container runs it on boot.
#
# Watch it with:  docker logs -f convoy-devops
# =============================================================================
set -euo pipefail
cd "${HOST_REPO_ROOT:?orchestrate_poc2.sh must run inside convoy-devops (HOST_REPO_ROOT unset)}"
S="DEVOPS/poc2/scripts"

# One procedure id shared by every step (register → kill chain → prove → advance).
export PROCEDURE_ID="${PROCEDURE_ID:-1}"

echo "════════════ [1/7] L1 + L2 bring-up (RoE) ════════════"
bash "$S/script1_up.sh" --no-debugger

echo "════════════ [2/7] declare + deploy roe_protocol on convoy-madara-roe ════════════"
bash "$S/script2_deploy-l2.sh"

echo "════════════ [3/7] 4 node accounts (detector/leader/interceptor/missile) + signer machines ════════════"
bash "$S/script3_generate-drone-accounts.sh"

echo "════════════ [4/7] open procedure ${PROCEDURE_ID} (RoE order + 3 signer pubkeys + program pin) ════════════"
bash "$S/script4_register-missions.sh"

echo "════════════ [5/7] kill chain — detector×2 → leader → interceptor → detector(BDA) ════════════"
bash "$S/script6_submit-telemetry.sh"

echo "════════════ [6/7] prove the kill chain + trigger L1 submission ════════════"
bash "$S/script7_prove-swarm.sh"

echo "════════════ [7/7] wait for L1 settlement, then commander advances the asset ════════════"
bash "$S/script8_advance.sh"

echo
echo "════════════ PoC2 complete ════════════"
echo "Procedure ${PROCEDURE_ID}: threat neutralised (STARK-verified) + asset advanced on L1."
echo "Verify on L1:"
echo "    RoeVerifier.proofCount()                 — the registered RoE proof"
echo "    RoeRegistry.neutralisedCount(${PROCEDURE_ID})          — threats neutralised"
echo "    RoeCommandLog.advanceCount()             — commander advance orders"