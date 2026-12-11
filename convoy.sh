#!/usr/bin/env bash
# =============================================================================
# convoy.sh — the ONLY host command. A thin dispatcher: it provides the TTY
# (Git Bash needs winpty) and then hands off to the real, co-located launcher.
# Exactly two subcommands; anything else prints the help page.
#
#   bash convoy.sh cli                                # CLI menu (missions)
#   bash convoy.sh cli --poc poc1 --scenario both-safe # scripted mission
#   bash convoy.sh cli --down all                     # teardown
#   bash convoy.sh world [port]                       # 3D world in the browser
#
# The host needs only Docker + git (+ a browser for `world`). Each launcher
# runs inside its own tiny container, so nothing Python/Cairo/forge lives on
# the host. Same command on every OS.
# =============================================================================
set -euo pipefail

usage() {
  cat <<'EOF'
convoy — naval convoy protection launcher

Usage:
  bash convoy.sh cli [args]      Headless mission launcher (arrow-key menu).
                                   args (optional, scripted runs):
                                     --poc poc1 --scenario both-safe
                                     --down all        (teardown)
  bash convoy.sh world [port]    Serve the 3D world (default port 8000),
                                   then open http://localhost:<port> .

The host needs only Docker + git (+ a browser for `world`).
EOF
}

# Git Bash (mintty) has no real console TTY, so `docker run -it` fails with
# "the input device is not a TTY". Re-exec once under winpty, which provides one
# — for BOTH modes, so the world server's Ctrl-C and the CLI's arrow keys work.
# The guard env var prevents an infinite re-exec loop; native Linux/macOS skip.
if [ -z "${CONVOY_WINPTY:-}" ] && command -v winpty >/dev/null 2>&1; then
  case "$(uname -s)" in
    MINGW*|MSYS*|CYGWIN*) exec env CONVOY_WINPTY=1 winpty bash "$0" "$@" ;;
  esac
fi

REPO_ROOT="$(cd "$(dirname "$0")" && pwd)"

case "${1:-}" in
  cli)
    shift
    exec bash "${REPO_ROOT}/SIMULATOR/cli/convoy_cli.sh" "$@"
    ;;
  world)
    shift
    exec bash "${REPO_ROOT}/SIMULATOR/world/convoy_world.sh" "$@"
    ;;
  ""|-h|--help|help)
    usage
    exit 0
    ;;
  *)
    printf 'convoy: unknown command: %s\n\n' "$1" >&2
    usage
    exit 2
    ;;
esac
