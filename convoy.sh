#!/usr/bin/env bash
# =============================================================================
# convoy.sh — the ONLY host command. Runs the headless launcher (convoy.py)
# INSIDE the convoy-simulator container, so the host needs only Docker + git
# (no host Python/questionary). The launcher drives the whole stack as sibling
# containers through the mounted docker socket — the same docker-out-of-docker
# model as convoy-devops.
#
#   bash convoy.sh                                    # interactive arrow-key menu
#   bash convoy.sh --poc poc1 --scenario both-safe    # scripted run
#   bash convoy.sh --down all                         # teardown
#
# Same command on every OS — on Windows + Git Bash it re-execs itself under
# winpty automatically so the arrow-key menu gets a real TTY.
# =============================================================================
set -euo pipefail

# Git Bash (mintty) has no real console TTY, so `docker run -it` fails with
# "the input device is not a TTY". Re-exec once under winpty, which provides one.
# The guard env var prevents an infinite re-exec loop; native Linux/macOS skip this.
if [ -z "${CONVOY_WINPTY:-}" ] && command -v winpty >/dev/null 2>&1; then
  case "$(uname -s)" in
    MINGW*|MSYS*|CYGWIN*) exec env CONVOY_WINPTY=1 winpty bash "$0" "$@" ;;
  esac
fi

REPO_ROOT="$(cd "$(dirname "$0")" && pwd)"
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
# After a build, wipe the build noise so only the menu shows when it hands off.
if ! docker image inspect convoy-simulator:latest >/dev/null 2>&1; then
  echo "[convoy] building convoy-simulator (first run only)…"
  docker build -t convoy-simulator:latest SIMULATOR/cli/
  clear 2>/dev/null || true
fi

# MSYS_NO_PATHCONV=1 stops Git Bash mangling the /run/... and /var/run/... paths.
MSYS_NO_PATHCONV=1 exec docker run -it --rm \
  -v /var/run/docker.sock:/var/run/docker.sock \
  -v "${SRC}:${HOST_REPO_ROOT}" \
  -w "${HOST_REPO_ROOT}" \
  -e HOST_REPO_ROOT="${HOST_REPO_ROOT}" \
  convoy-simulator:latest "$@"
