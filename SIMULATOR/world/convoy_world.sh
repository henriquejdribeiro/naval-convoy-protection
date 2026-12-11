#!/usr/bin/env bash
# =============================================================================
# convoy_world.sh — serves the 3D SIMULATOR world (serve.py) INSIDE the
# convoy-world container, so the host needs only Docker to fly a drone in the
# browser (no host Python).
#
# Unlike the CLI, the world server launches NOTHING — it only serves the
# three.js files and writes telemetry JSON — so there is NO docker socket and
# NO daemon-path trick: the repo is mounted at a plain /repo.
#
# Invoked by the root convoy.sh dispatcher (which handles the winpty re-exec):
#   bash convoy.sh world            # port 8000
#   bash convoy.sh world 9000       # custom port
# =============================================================================
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "${REPO_ROOT}"

PORT="${1:-8000}"

# Bind source as Docker Desktop expects it from Git Bash: C:/Users/... .
case "${REPO_ROOT}" in
  /[a-z]/*) d="$(printf '%s' "${REPO_ROOT}" | cut -c2 | tr 'a-z' 'A-Z')"; SRC="${d}:${REPO_ROOT#/?}" ;;
  *)        SRC="${REPO_ROOT}" ;;
esac

# Build the world image on first run (tiny: just python3 stdlib — serve.py has
# no deps). Quiet build + erase-in-place, same pattern as the CLI launcher.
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
# CONVOY_BIND=0.0.0.0 makes serve.py listen on the container's eth0 (Docker's
# port-publish forwards there, NOT to container loopback). We publish ONLY to
# the host's 127.0.0.1, so the server stays unreachable off this machine —
# the same guarantee as the bare-host 127.0.0.1 bind, enforced by Docker instead.
MSYS_NO_PATHCONV=1 exec docker run -it --rm \
  -p "127.0.0.1:${PORT}:${PORT}" \
  -e CONVOY_BIND=0.0.0.0 \
  -v "${SRC}:/repo" \
  -w /repo/SIMULATOR/world \
  convoy-world:latest "${PORT}"
