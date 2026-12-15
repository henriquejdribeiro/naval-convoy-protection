#!/usr/bin/env bash
# =============================================================================
# convoy_world.sh — serves the 3D SIMULATOR world (serve.py) INSIDE the
# convoy-world container, so the host needs only Docker to play in the browser.
#
# The world container is ALSO the game's control bridge + factory trigger:
#   • it mounts the host docker socket, so serve.py can `docker exec` the node
#     containers and stream their logs to the browser;
#   • the gold "Factory provisioned" button in the game POSTs to serve.py, which
#     runs the real bring-up (script0 → convoy-devops → orchestrate, game mode)
#     — the SAME docker-out-of-docker model as convoy-cli. So the world container
#     mounts the repo at its HOST (daemon) path, exactly like convoy_cli.sh, and
#     carries bash + the compose plugin so it can run script0.
#
# `bash convoy.sh world` just SERVES — it provisions nothing. The user picks
# Play in the browser and clicks the factory button to provision.
#
# Invoked by the root convoy.sh dispatcher (which handles the winpty re-exec):
#   bash convoy.sh world            # port 8000
#   bash convoy.sh world 9000       # custom port
# =============================================================================
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "${REPO_ROOT}"

PORT="${1:-8000}"

# HOST_REPO_ROOT = the repo path AS THE DOCKER DAEMON SEES IT (same translation
# convoy_cli.sh uses). serve.py runs script0 from here, so its inner compose
# `source: .` binds resolve to real host paths.
case "${REPO_ROOT}" in
  /[a-z]/*) HOST_REPO_ROOT="/run/desktop/mnt/host${REPO_ROOT}" ;;
  *)        HOST_REPO_ROOT="${REPO_ROOT}" ;;
esac

# The -v SOURCE as Docker Desktop expects it from Git Bash: C:/Users/... .
case "${REPO_ROOT}" in
  /[a-z]/*) d="$(printf '%s' "${REPO_ROOT}" | cut -c2 | tr 'a-z' 'A-Z')"; SRC="${d}:${REPO_ROOT#/?}" ;;
  *)        SRC="${REPO_ROOT}" ;;
esac

# Build the world image on first run (python3 stdlib + docker-cli + compose +
# bash). Quiet build + erase-in-place, same pattern as the CLI launcher.
if ! docker image inspect convoy-world:latest >/dev/null 2>&1; then
  printf '[convoy] building convoy-world (first run only)… '
  build_log="$(mktemp 2>/dev/null || echo "${TMPDIR:-/tmp}/convoy-world-build.$$.log")"
  if DOCKER_BUILDKIT=1 docker build --progress=plain -t convoy-world:latest \
       SIMULATOR/world/ >"${build_log}" 2>&1; then
    rm -f "${build_log}"; printf '\r\033[2K'
  else
    printf 'failed.\n\n'; cat "${build_log}"; rm -f "${build_log}"; exit 1
  fi
fi

echo "[convoy] world → http://localhost:${PORT}   (Ctrl-C to stop)"
echo "[convoy] open it, pick Play, then click “Factory provisioned” to bring the convoy up."
# CONVOY_BIND=0.0.0.0 → serve.py listens on the container eth0 (Docker's
# port-publish forwards there). We publish ONLY to the host's 127.0.0.1.
#
# Mounted like convoy-cli: repo at the daemon path + the docker socket, so the
# factory button's bring-up (script0) runs with host-resolvable bind paths.
# MSYS_NO_PATHCONV=1 stops Git Bash mangling the /run/... and /var/run/... paths.
MSYS_NO_PATHCONV=1 exec docker run -it --rm \
  -p "127.0.0.1:${PORT}:${PORT}" \
  -e CONVOY_BIND=0.0.0.0 \
  -e HOST_REPO_ROOT="${HOST_REPO_ROOT}" \
  -v "${SRC}:${HOST_REPO_ROOT}" \
  -v /var/run/docker.sock:/var/run/docker.sock \
  -w "${HOST_REPO_ROOT}/SIMULATOR/world" \
  convoy-world:latest "${PORT}"
