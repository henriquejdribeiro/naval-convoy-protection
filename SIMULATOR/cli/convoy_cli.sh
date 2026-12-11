#!/usr/bin/env bash
# =============================================================================
# convoy_cli.sh — runs the headless launcher (convoy.py) INSIDE the
# convoy-simulator container, so the host needs only Docker + git (no host
# Python/questionary). The launcher drives the whole stack as sibling
# containers through the mounted docker socket — docker-out-of-docker, the
# same model as convoy-devops.
#
# Invoked by the root convoy.sh dispatcher, which already handles the winpty
# re-exec; this script assumes it has a real TTY.
# =============================================================================
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "${REPO_ROOT}"

# HOST_REPO_ROOT = the repo path AS THE DOCKER DAEMON SEES IT. On Docker Desktop
# (Windows) the engine VM maps the drives under /run/desktop/mnt/host/<drive>; on
# native Linux/macOS the path is already daemon-visible. The simulator container
# mounts the repo at THIS path and cd's there, so the compose `source: .` inside
# it resolves to a real host path — exactly what convoy-devops relies on.
case "${REPO_ROOT}" in
  /[a-z]/*) HOST_REPO_ROOT="/run/desktop/mnt/host${REPO_ROOT}" ;;
  *)        HOST_REPO_ROOT="${REPO_ROOT}" ;;
esac

# The -v SOURCE as Docker Desktop expects it from Git Bash: C:/Users/... (the
# /c/Users/... form isn't accepted as a bind source). Native Linux/macOS: as-is.
case "${REPO_ROOT}" in
  # tr (not bash-4 ${d^^}) keeps this portable down to macOS's bash 3.2.
  /[a-z]/*) d="$(printf '%s' "${REPO_ROOT}" | cut -c2 | tr 'a-z' 'A-Z')"; SRC="${d}:${REPO_ROOT#/?}" ;;   # /c/Users -> C:/Users
  *)        SRC="${REPO_ROOT}" ;;
esac

# Build the launcher image on first run (tiny: docker CLI + python + questionary).
# Build QUIETLY: BuildKit's live progress UI redraws the screen and mintty/winpty
# won't honour an ANSI scrollback-wipe afterwards, so instead of clearing the
# noise we never print it — log to a temp file, show one line, and only dump the
# log if the build fails. The single status line is then erased in place so the
# menu is effectively the only thing on screen.
if ! docker image inspect convoy-simulator:latest >/dev/null 2>&1; then
  printf '[convoy] building convoy-simulator (first run only)… '
  build_log="$(mktemp 2>/dev/null || echo "${TMPDIR:-/tmp}/convoy-build.$$.log")"
  if DOCKER_BUILDKIT=1 docker build --progress=plain -t convoy-simulator:latest \
       SIMULATOR/cli/ >"${build_log}" 2>&1; then
    rm -f "${build_log}"
    printf '\r\033[2K'   # \r + erase-line: wipe the status line
  else
    printf 'failed.\n\n'; cat "${build_log}"; rm -f "${build_log}"; exit 1
  fi
fi

# MSYS_NO_PATHCONV=1 stops Git Bash mangling the /run/... and /var/run/... paths.
MSYS_NO_PATHCONV=1 exec docker run -it --rm \
  -v /var/run/docker.sock:/var/run/docker.sock \
  -v "${SRC}:${HOST_REPO_ROOT}" \
  -w "${HOST_REPO_ROOT}" \
  -e HOST_REPO_ROOT="${HOST_REPO_ROOT}" \
  convoy-simulator:latest "$@"
