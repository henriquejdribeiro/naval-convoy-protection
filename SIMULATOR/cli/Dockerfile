# =============================================================================
# convoy-simulator — containerised headless launcher (SIMULATOR/cli/convoy.py).
#
# Removes host Python/questionary: the host needs only Docker + git. The launcher
# drives the whole stack as SIBLING containers through the mounted docker socket
# (docker-out-of-docker), exactly like convoy-devops. The repo + socket are
# bind-mounted at RUNTIME by convoy.sh, so this image is pure toolchain — no repo
# is COPY'd in, and it rarely needs a rebuild.
#
#   build:  docker build -t convoy-simulator:latest SIMULATOR/cli/
#   run:    (handled by convoy.sh — mounts repo at ${HOST_REPO_ROOT} + the socket)
# =============================================================================
FROM docker:cli

# docker CLI is already here; add the compose + buildx plugins (script0 uses
# `docker compose` and `docker build`), bash (script0/teardown are bash), and
# python3 + questionary (the launcher itself).
RUN apk add --no-cache python3 py3-pip bash docker-cli-compose docker-cli-buildx \
 && pip install --no-cache-dir --break-system-packages questionary

# Inside a Linux container convoy.py's git-bash hunt has nothing to find; point it
# straight at /bin/bash so it never falls back to a wrong shell.
ENV CONVOY_BASH=/bin/bash

# Default workdir; convoy.sh overrides it with -w ${HOST_REPO_ROOT} (the
# daemon-visible host path) so the compose `source: .` mounts resolve correctly.
WORKDIR /repo

ENTRYPOINT ["python3", "SIMULATOR/cli/convoy.py"]
