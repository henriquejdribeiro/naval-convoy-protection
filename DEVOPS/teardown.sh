#!/usr/bin/env bash
# =============================================================================
# DEVOPS/teardown.sh — tear the convoy stack back down to a clean slate.
#
# The two PoCs SHARE the L1 Besu chain, the convoy-l1 network, the key/TLS
# volumes and deterministic contract addresses, so they can never run at the
# same time — you teardown between runs. This script removes:
#   • every convoy-* container
#   • the chosen PoC's compose stacks (down -v → named + anonymous volumes)
#   • every convoy / naval-convoy / madara volume (keys, TLS vaults, besu +
#     madara chain data — the part a `name=convoy-` filter alone misses)
#   • the convoy-l1 network
#   • host-side scratch (.tmp-l1/.tmp-l2, bootstrap/output, deployments/local.env,
#     DEVOPS/<poc>/.env, stray deploy logs)
#   • game telemetry (SIMULATOR/poc1/game/telemetry/* — every drone folder)
# It NEVER removes built images (expensive to rebuild) unless you pass --images.
#
# Usage:
#   bash DEVOPS/teardown.sh              # full clean slate (both PoCs)  ← default
#   bash DEVOPS/teardown.sh poc1         # only PoC1 compose stacks + its scratch
#   bash DEVOPS/teardown.sh poc2         # only PoC2 compose stacks + its scratch
#   bash DEVOPS/teardown.sh --keep-scratch   # leave host-side .tmp/env/bootstrap
#   bash DEVOPS/teardown.sh --images         # ALSO remove convoy-* built images
#   bash DEVOPS/teardown.sh --dry-run        # show what would be removed, do nothing
# (flags combine with a scope, e.g. `bash DEVOPS/teardown.sh poc2 --images`)
# =============================================================================
set -uo pipefail   # NOT -e: a teardown must continue past already-gone resources

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "${REPO_ROOT}"

SCOPE=all
KEEP_SCRATCH=0
RM_IMAGES=0
DRY=0

while [ $# -gt 0 ]; do
    case "$1" in
        all|poc1|poc2)   SCOPE="$1" ;;
        --keep-scratch)  KEEP_SCRATCH=1 ;;
        --images)        RM_IMAGES=1 ;;
        --dry-run|-n)    DRY=1 ;;
        -h|--help)       sed -n '2,25p' "$0"; exit 0 ;;
        *) echo "teardown: unknown arg '$1' (use: all|poc1|poc2 [--keep-scratch] [--images] [--dry-run])"; exit 2 ;;
    esac
    shift
done

say(){ echo "[teardown] $*"; }
run(){ echo "  + $*"; [ "${DRY}" -eq 1 ] || "$@"; }

# ── compose down for a PoC (every overlay script1 brings up) ────────────────
compose_down(){  # $1 = poc1|poc2
    local p="$1"
    local files=(
        -f "LAYER1/${p}/docker-compose.l1.yml"
        -f "LAYER1/${p}/docker-compose.tls.yml"
        -f "LAYER2/${p}/docker-compose.l2.yml"
        -f "LAYER2/${p}/docker-compose.tls.yml"
        -f "PROOF/${p}/docker-compose.tls.yml"
        -f "DEVOPS/${p}/docker-compose.devops.yml"
    )
    say "compose down -v (${p})"
    if [ "${DRY}" -eq 1 ]; then
        echo "  + docker compose --project-directory . ${files[*]} down -v --remove-orphans"
    else
        docker compose --project-directory . "${files[@]}" down -v --remove-orphans 2>/dev/null || true
    fi
}

# ── host-side scratch for a PoC ─────────────────────────────────────────────
rm_scratch(){  # $1 = poc1|poc2
    local p="$1"
    local paths=(
        "SIMULATOR/${p}/demo/.tmp-l1"
        "SIMULATOR/${p}/demo/.tmp-l2"
        "LAYER1/${p}/bootstrap/output"
        "DEVOPS/${p}/.env"
    )
    [ "${p}" = "poc2" ] && paths+=( "LAYER1/poc2/contracts_solidity/deploy-roe-l1.log" )
    say "removing ${p} host scratch"
    local x
    for x in "${paths[@]}"; do
        [ -e "${x}" ] || continue
        if git ls-files --error-unmatch "${x}" >/dev/null 2>&1; then
            echo "  (skip tracked: ${x})"; continue
        fi
        run rm -rf "${x}"
    done

    # game telemetry: wipe ALL drone folders/files so each game starts clean
    # (gameplay output, not run state — removed unconditionally, tracked or not;
    #  the telemetry/ dir itself stays so serve.py can recreate drone folders).
    if [ "${p}" = "poc1" ]; then
        local tele="SIMULATOR/poc1/game/telemetry"
        if [ -d "${tele}" ] && [ -n "$(ls -A "${tele}" 2>/dev/null)" ]; then
            say "wiping game telemetry (${tele}/*)"
            run find "${tele}" -mindepth 1 -not -name '.gitkeep' -delete
        fi
    fi
}

# =============================================================================
say "scope=${SCOPE}  keep_scratch=${KEEP_SCRATCH}  images=${RM_IMAGES}  dry_run=${DRY}"
say "repo=${REPO_ROOT}"

# 1. compose down for the chosen PoC(s)
case "${SCOPE}" in
    poc1) compose_down poc1 ;;
    poc2) compose_down poc2 ;;
    all)  compose_down poc1 ; compose_down poc2 ;;
esac

# 2. sweep any convoy-* container still standing (devops operator, stray machines)
say "removing convoy-* containers"
CIDS="$(docker ps -aq --filter name=convoy- 2>/dev/null || true)"
if [ -n "${CIDS}" ]; then
    # shellcheck disable=SC2086
    run docker rm -f ${CIDS}
else
    echo "  (none)"
fi

# 2b. stray madara bootstrapper-v2 containers (deploy the Starknet cores; NOT convoy-* named)
say "removing stray bootstrapper-v2 containers"
BIDS="$(docker ps -a --format '{{.ID}} {{.Image}}' 2>/dev/null | awk '/madara-alliance\/bootstrapper-v2/ {print $1}')"
if [ -n "${BIDS}" ]; then
    # shellcheck disable=SC2086
    run docker rm -f ${BIDS}
else
    echo "  (none)"
fi

# 3. remove every convoy / naval-convoy / madara volume (keys, TLS, besu + madara data)
say "removing convoy / naval-convoy / madara volumes"
VOLS="$(docker volume ls -q 2>/dev/null | grep -Ei 'convoy|madara' || true)"
if [ -n "${VOLS}" ]; then
    # shellcheck disable=SC2086
    run docker volume rm ${VOLS}
else
    echo "  (none)"
fi

# 4. drop the shared L1 network (compose down removed the project default net)
say "removing convoy-l1 network"
docker network ls --format '{{.Name}}' 2>/dev/null | grep -qx convoy-l1 \
    && run docker network rm convoy-l1 \
    || echo "  (gone)"

# 5. host-side scratch (unless kept)
if [ "${KEEP_SCRATCH}" -eq 1 ]; then
    say "keeping host scratch (--keep-scratch)"
else
    case "${SCOPE}" in
        poc1) rm_scratch poc1 ;;
        poc2) rm_scratch poc2 ;;
        all)  rm_scratch poc1 ; rm_scratch poc2 ;;
    esac
fi

# 6. optional: built images (off by default — rebuilds are slow)
if [ "${RM_IMAGES}" -eq 1 ]; then
    say "removing convoy-* built images (--images)"
    IMGS="$(docker image ls --format '{{.Repository}}:{{.Tag}}' 2>/dev/null | grep -Ei '^convoy-' || true)"
    if [ -n "${IMGS}" ]; then
        # shellcheck disable=SC2086
        run docker image rm ${IMGS}
    else
        echo "  (none)"
    fi
else
    say "keeping built images (prover/cairo-builder/devops) — pass --images to drop them"
fi

say "done — clean slate. Next: bash SIMULATOR/<poc>/demo/scripts/script0_devops.sh"