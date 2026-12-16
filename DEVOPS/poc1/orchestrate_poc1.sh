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
SCENARIO="${CONVOY_SCENARIO:-area-safe}"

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

# ── GAME MODE: provisioned through register; the commander watchers are
# held and the drones/provers will react to the REAL open the human fires
# from the 3D world. Stop orchestrating here.
if [ "${CONVOY_GAME_MODE:-0}" = "1" ]; then
  echo
  echo "════════════ GAME MODE — convoy provisioned + registered ════════════"
  echo "[game] watchers held. Open the mission + advance from the 3D world."
  exit 0
fi

phase open
echo "════════════ [5/8] commander opens the missions autonomously (no host trigger) ════════════"
# openMission moved OUT of script4 into the commander's OWN watch-open.sh (launched
# from boot by compose, alongside watch-advance). It watches L1 until each mission
# is registered + configured, then fires Registry.openMission ITSELF under its
# standing order / console / game button. The orchestrator only OBSERVES.
echo "[observe] waiting for the commander to open both missions on its own (read-only)…"
for _ in $(seq 1 60); do           # ~5 min budget
    lg=$(docker logs --tail 60 convoy-commander 2>&1 || true)
    case "$lg" in
        *"both missions OPEN"*) echo "[observe] commander opened both missions ✓"; break ;;
        *"open FAILED"*)        echo "[observe] commander watcher reported an open error — see its log" ;;
    esac
    sleep 5
done

phase submit
echo "════════════ [6/7] drones fly autonomously — each submits its own telemetry ════════════"
# No host trigger: every convoy-machine-<swarm>-<id> runs its OWN watcher from
# boot (compose entrypoint watch-submit.sh) — it waits for its identity + the
# factory-published convoy_protocol address, watches its L2 node for the mission
# to open, then stamps -> signs -> submits itself. Here the orchestrator only
# OBSERVES the drones' own logs (read-only; no exec) until each has submitted
# or stood down, so proving reads a complete swarm.
echo "[observe] waiting for all drones to submit on their own (read-only)…"
machines="convoy-machine-alpha-1 convoy-machine-alpha-2 convoy-machine-alpha-3 convoy-machine-alpha-4 convoy-machine-alpha-5 convoy-machine-bravo-1 convoy-machine-bravo-2 convoy-machine-bravo-3 convoy-machine-bravo-4 convoy-machine-bravo-5"
for _ in $(seq 1 240); do          # ~20 min budget while drones gate + submit
    pending=""
    for m in $machines; do
        lg=$(docker logs --tail 40 "$m" 2>&1 || true)
        case "$lg" in
            *"submitted ✓"*|*"vanished this mission"*) : ;;                 # settled
            *"submit FAILED"*) echo "[observe] $m reported submit FAILED — see its log" ;;  # terminal
            *) pending="$pending $m" ;;
        esac
    done
    [ -z "$pending" ] && { echo "[observe] all drones settled ✓"; break; }
    sleep 5
done
[ -n "${pending:-}" ] && echo "[observe] still pending after budget:$pending (proving may read partial telemetry)"

phase prove
echo "════════════ [7/8] provers prove autonomously — each fetches + proves its own swarm ════════════"
# No host trigger: each convoy-prover-api-<swarm> runs its OWN watch-prove.sh — it
# senses when its swarm has fully reported on L2 (all n_drones submitted), self-
# fetches the swarm telemetry, and triggers its own engine to prove + submit. A
# swarm still incomplete at its mission window deadline DECLINES (no proof -> no
# verdict -> convoy HOLDs). The orchestrator only OBSERVES (read-only; no exec);
# proving + L1 submission then run async, and step 8 waits for the dual-safe verdict.
split prove_start
echo "[observe] waiting for both provers to decide (fetch+prove, or hold)…"
for _ in $(seq 1 240); do
    pend=""
    for sw in alpha bravo; do
        lg=$(docker logs --tail 200 "convoy-prover-api-$sw" 2>&1 || true)
        case "$lg" in
            *"triggering prove+submit"*) : ;;
            *"DECLINING to prove"*) echo "[observe] $sw prover declined — swarm incomplete, will HOLD" ;;
            *) pend="$pend $sw" ;;
        esac
    done
    [ -z "$pend" ] && { echo "[observe] both provers engaged ✓ (proving + L1 submission run async)"; break; }
    sleep 5
done
split prove_end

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
