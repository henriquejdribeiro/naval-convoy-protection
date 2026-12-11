# convoy-world — the 3D SIMULATOR world server (serve.py).
# Pure Python stdlib, no deps: the image is just a Python runtime. The repo
# (serve.py + the three.js world) is bind-mounted at runtime, not COPY'd, so
# edits to the world show up on the next run with no rebuild.
FROM python:3.12-alpine
# Unbuffered stdout so the "world -> http://localhost:…" line appears at once.
ENV PYTHONUNBUFFERED=1
# No docker socket, no extra packages: serve.py only serves files + writes
# telemetry JSON into the mounted repo. Port + bind come in at runtime
# (argv[1] and CONVOY_BIND); workdir is set with `docker run -w`.
ENTRYPOINT ["python3", "serve.py"]
