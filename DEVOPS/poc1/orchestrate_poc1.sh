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
echo "════════════ [1/8] L1 + L2 bring-up ════════════"
bash "$S/script1_up.sh" --no-debugger

phase deploy
echo "════════════ [2/8] declare + deploy convoy_protocol on both Madaras ════════════"
bash "$S/script2_deploy-l2.sh" --swarm both

echo "════════════ [3/8] 10 drone accounts + per-drone signer machines (auto-funded) ════════════"
bash "$S/script3_generate-drone-accounts.sh" --swarm both

# Stamp the mission ORDER time once, in real PC unix seconds, and share it with
# the register step (Registry.deploy ts_start) AND the drones (each reads it back from L2 to stamp its own telemetry), so the
# proof's time window is anchored to the real moment the order is issued.
export TS_START="$(date +%s)"
echo "════════════ [4/8] register missions (order ts_start=${TS_START}) ════════════"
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
echo "════════════ [6/8] drones fly autonomously — each submits its own telemetry ════════════"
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
for _ in $(seq 1 300); do          # ~25 min budget while the two Stone proofs settle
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

# ── final L1 verdict — authoritative outcome, read straight from the settlement layer ──
# Every scenario ends with one unambiguous line: area-safe ADVANCES; the HOLD
# scenarios (bravo-detection, alpha-noncoverage) read as a deliberate outcome,
# not a vague timeout. isMissionClosed() marks a mission whose wall-clock window
# elapsed without going SAFE — a late or never-produced proof can no longer flip it.
echo
echo "════════════ L1 verdict (read from the settlement layer) ════════════"
docker run --rm --network convoy-l1 -v convoy-l1-deployments:/deploy:ro \
  ghcr.io/foundry-rs/foundry:latest -c '
    . /deploy/addresses.env
    RPC=http://convoy-tls-devops:18545
    s1=$(cast call "$REGISTRY_ADDR"     "isMissionSafe(uint256)(bool)"   1 --rpc-url "$RPC" 2>/dev/null)
    s2=$(cast call "$REGISTRY_ADDR"     "isMissionSafe(uint256)(bool)"   2 --rpc-url "$RPC" 2>/dev/null)
    c1=$(cast call "$REGISTRY_ADDR"     "isMissionClosed(uint256)(bool)" 1 --rpc-url "$RPC" 2>/dev/null)
    c2=$(cast call "$REGISTRY_ADDR"     "isMissionClosed(uint256)(bool)" 2 --rpc-url "$RPC" 2>/dev/null)
    adv=$(cast call "$COMMAND_LOG_ADDR" "advanceCount()(uint256)"           --rpc-url "$RPC" 2>/dev/null)
    tag() { if [ "$1" = "true" ]; then printf "SAFE"; elif [ "$2" = "true" ]; then printf "NOT verified [window CLOSED]"; else printf "NOT verified"; fi; }
    echo "  mission 1 (alpha): $(tag "$s1" "$c1")"
    echo "  mission 2 (bravo): $(tag "$s2" "$c2")"
    echo "  advanceCount:      ${adv:-?}"
    if [ "$s1" = "true" ] && [ "$s2" = "true" ]; then
      echo "  ✓ DUAL-SAFE — convoy ADVANCED."
    else
      echo "  ✗ HELD — convoy does NOT advance (a swarm was not cryptographically verified SAFE)."
    fi
  ' 2>&1 | sed "s/^/    /" || echo "    [verdict] could not read L1 (check convoy-tls-devops / deploy record)"