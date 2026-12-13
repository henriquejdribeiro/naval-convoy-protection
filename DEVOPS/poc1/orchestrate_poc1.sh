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
# the register step (Registry.deploy ts_start) AND the drones (each reads it back from L2 to stamp its own telemetry), so the
# proof's time window is anchored to the real moment the order is issued.
export TS_START="$(date +%s)"
echo "════════════ [4/7] register missions (order ts_start=${TS_START}) ════════════"
bash "$S/script4_register-missions.sh" --swarm both


phase submit
echo "════════════ [6/7] submit telemetry — 2 swarms × 5 drones ════════════"
for sw in alpha bravo; do
  for d in 1 2 3 4 5; do
      bash "$S/script6_submit-telemetry.sh" "$sw" "$d" "LAYER2/poc1/scenarios/${SCENARIO}/${sw}_${d}.json"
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
echo "════════════ [8/8] commander advances autonomously (no host trigger) ════════════"
# script8 is GONE. The commander runs its OWN watcher from boot (compose launches
# LAYER1/poc1/node/watch-advance.sh). It watches L1 for dual-safe FOR ITSELF and
# issues ADVANCE under its standing order / a human console / the game button.
# Here the orchestrator only OBSERVES the node's decision — it triggers nothing.
echo "[observe] following the commander's own decision via its log (read-only; no exec into the node)…"
obs=0
for _ in $(seq 1 240); do          # ~20 min budget while the two Stone proofs settle
    lg=$(docker logs --tail 60 convoy-commander 2>&1 || true)
    case "$lg" in
        *"advanced (advanceCount"*) echo "[observe] commander ADVANCED the convoy ✓"; obs=1; break ;;
        *"commander DENIED"*)       echo "[observe] commander HELD the convoy (decision: no)"; obs=1; break ;;
        *"advance.sh failed"*)      echo "[observe] commander watcher reported an error — see its log"; obs=1; break ;;
    esac
    sleep 5
done
docker logs --tail 40 convoy-commander 2>&1 | sed 's/^/    [commander] /' || true
phase end

echo
echo "════════════ PoC1 launched ════════════"
if [ "$obs" = "1" ]; then
    echo "The commander node observed dual-safe and decided autonomously (see [commander] log above)."
else
    echo "Proving/submission may still be settling ASYNC — the commander advances on its own when dual-safe."
    echo "Follow it:  docker logs -f convoy-commander"
fi
