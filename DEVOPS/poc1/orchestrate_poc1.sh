#!/usr/bin/env bash
# =============================================================================
# orchestrate_poc1.sh — runs INSIDE convoy-devops (started by script0_devops.sh).
#
# Executes the full PoC in order — the exact README sequence — calling the
# existing mission scripts in DEVOPS/poc1/scripts/ . You never run this
# directly on the host; the devops container runs it automatically on boot.
#
# Watch it with:  docker logs -f convoy-devops
# =============================================================================
set -euo pipefail
cd "${HOST_REPO_ROOT:?orchestrate_poc1.sh must run inside convoy-devops (HOST_REPO_ROOT unset)}"
S="DEVOPS/poc1/scripts"
SCENARIO="${CONVOY_SCENARIO:-both-safe}"

# ── performance capture — all no-ops unless the CLI set CONVOY_METRICS_DIR ────
METRICS_DIR="${CONVOY_METRICS_DIR:-}"
phase(){ [ -n "$METRICS_DIR" ] && echo "$1 $(date +%s)" >> "$METRICS_DIR/phases.txt"; return 0; }
split(){ [ -n "$METRICS_DIR" ] && echo "$1 $(date +%s)" >> "$METRICS_DIR/prove_splits.txt"; return 0; }

phase setup
echo "════════════ [1/7] L1 + L2 bring-up ════════════"
bash "$S/script1_up.sh" --no-debugger

phase deploy
echo "════════════ [2/7] declare + deploy convoy_protocol on both Madaras ════════════"
bash "$S/script2_deploy-l2.sh" --swarm both

echo "════════════ [3/7] 10 drone accounts + per-drone signer machines (auto-funded) ════════════"
bash "$S/script3_generate-drone-accounts.sh" --swarm both

# Stamp the mission ORDER time once, in real PC unix seconds, and share it with
# the register step (Registry.deploy ts_start) AND the telemetry generator, so the
# proof's time window is anchored to the real moment the order is issued.
export TS_START="$(date +%s)"
echo "════════════ [4/7] register missions (order ts_start=${TS_START}) ════════════"
bash "$S/script4_register-missions.sh" --swarm both

echo "════════════ [5/7] generate ${SCENARIO} scenario ════════════"
python3 "$S/script5_generate-mission.py" --scenario "${SCENARIO}" --output-dir SIMULATOR/poc1/demo/scenarios/

phase submit
echo "════════════ [6/7] submit telemetry — 2 swarms × 5 drones ════════════"
for sw in alpha bravo; do
  for d in 1 2 3 4 5; do
      bash "$S/script6_submit-telemetry.sh" "$sw" "$d" "SIMULATOR/poc1/demo/scenarios/${SCENARIO}/${sw}_${d}.json"
  done
done

phase prove
echo "════════════ [7/8] prove both swarms (sequential, isolated splits) ════════════"
split alpha_start
bash "$S/script7_prove-swarm.sh" alpha
split alpha_end
split bravo_start
bash "$S/script7_prove-swarm.sh" bravo
split bravo_end

phase advance
echo "════════════ [8/8] wait for L1 dual-safe verdict → commander advances ════════════"
# best-effort: a slow/failed prove must NOT abort the pipeline (orchestrator runs
# under `set -e`). script8 still prints exactly why it held if it doesn't advance.
bash "$S/script8_advance.sh" || echo "[orchestrate] step 8 did not complete (prove slow/failed or not dual-safe) — see script8 output above"
phase end

echo
echo "════════════ PoC1 launched ════════════"
echo "If step 8 advanced: both swarm proofs verified on L1, convoy dual-safe, commander issued ADVANCE."
echo "If it held: proving + L1 submission are still running ASYNC in the prover containers."
echo "Re-check / finish manually:"
echo "    docker logs -f convoy-prover-api-alpha / -bravo   # proving + submission"
echo "    bash DEVOPS/poc1/scripts/script8_advance.sh        # re-run the wait→advance when ready"