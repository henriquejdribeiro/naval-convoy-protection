# convoy-world — the 3D SIMULATOR world server (serve.py) AND the game's
# factory trigger + control bridge. The repo (serve.py + the three.js world) is
# bind-mounted at runtime, not COPY'd, so edits show up on the next run.
FROM python:3.12-alpine
# Unbuffered stdout so the "world -> http://localhost:…" line appears at once.
ENV PYTHONUNBUFFERED=1
# docker CLI + compose plugin + bash: serve.py drives the node containers via the
# mounted /var/run/docker.sock (docker-out-of-docker, same as convoy-cli) AND
# runs the host bring-up (script0 → convoy-devops → orchestrate) when the game's
# factory button is clicked. script0/teardown are bash and use `docker compose`.
RUN apk add --no-cache docker-cli docker-cli-compose bash
# Port + bind come in at runtime (argv[1] and CONVOY_BIND); workdir via -w.
ENTRYPOINT ["python3", "serve.py"]
