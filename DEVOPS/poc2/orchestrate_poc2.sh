#!/usr/bin/env bash
# =============================================================================
# orchestrate_poc2.sh — runs INSIDE convoy-devops (started by poc2 script0).
# For now: bring-up only (script1). script2–7 are still being adapted for RoE.
# Watch with:  docker logs -f convoy-devops
# =============================================================================
set -euo pipefail
cd "${HOST_REPO_ROOT:?orchestrate_poc2.sh must run inside convoy-devops (HOST_REPO_ROOT unset)}"
S="DEVOPS/poc2/scripts"

echo "════════════ [1/1] PoC2 L1 + L2 bring-up (RoE) ════════════"
bash "$S/script1_up.sh" --no-debugger

echo
echo "════════════ PoC2 bring-up complete ════════════"
echo "Up: RoeRegistry/RoeVerifier on L1 · madara-roe + pathfinder-roe + 4 node machines + TLS mesh."
echo "Not yet wired: script2 (deploy roe_protocol) · script3 (node accounts) · script4 (register) · script6 (kill-chain) · script7 (prove)."