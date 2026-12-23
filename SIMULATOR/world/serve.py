#!/usr/bin/env python3
"""serve.py — static server for the SIMULATOR world + drone telemetry writer
+ the game's control bridge to the node containers.

Drop-in replacement for `python3 -m http.server` (pure stdlib, no deps):

    python3 serve.py [port]          # default 8000

Serves this directory (SIMULATOR/world) AND:

    POST /api/telemetry/<drone>      body = telemetry JSON (fly-a-drone writes)
        -> writes SIMULATOR/poc1/game/telemetry/<drone>/<drone>_telemetry.json

    POST /api/exec                   body = {"node","action","args":[...]}
        -> runs a WHITELISTED node script via `docker exec` (game controls)
    GET  /api/stream?name=<node>     -> live `docker logs -f` as Server-Sent Events

The exec/stream endpoints need the host docker socket mounted (convoy_world.sh
does this). They are strictly whitelisted — only known node containers and
known node scripts, with tightly-validated args — so the socket is a game
controller, never an arbitrary shell.

Bound to 127.0.0.1 only (it writes to disk + drives docker, so it must not be
reachable off this machine). <drone> is restricted to [A-Za-z0-9_-] so it can
never escape the telemetry directory.
"""
import http.server
import socketserver
import json
import os
import re
import sys
import datetime
import subprocess
import threading
import random

WEBAPP_DIR = os.path.dirname(os.path.abspath(__file__))      # SIMULATOR/world
SIM_DIR = os.path.dirname(WEBAPP_DIR)                         # SIMULATOR
# repo root as the docker daemon sees it (convoy_world.sh sets HOST_REPO_ROOT);
# the factory bring-up (script0 + teardown) runs from here.
REPO_ROOT = os.environ.get("HOST_REPO_ROOT") or os.path.dirname(SIM_DIR)
BRINGUP_LOCK = threading.Lock()                              # one factory bring-up at a time
JOBS = {}                                                    # async long-action results: key -> {status, ok, code, out}
JOBS_LOCK = threading.Lock()
ASYNC_ACTIONS = {"finalize", "prove", "report"}             # run DETACHED (minutes) → browser polls /api/job

def _run_job(key, cmd, tmo):                                 # runs a long docker exec off the HTTP thread
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=tmo)
        res = {"status": "done", "ok": r.returncode == 0, "code": r.returncode,
               "out": (r.stdout or "") + (r.stderr or "")}
    except subprocess.TimeoutExpired:
        res = {"status": "done", "ok": False, "code": -1, "out": "exec timed out"}
    except Exception as e:  # noqa: BLE001
        res = {"status": "done", "ok": False, "code": -1, "out": "exec error: %s" % e}
    with JOBS_LOCK:
        JOBS[key] = res


# ── map a REAL running container name → (unit id, role) by naming convention ──
# This is read live from `docker ps`; the game never gets the inventory from
# the demo — it asks the bridge, which reports exactly what is running.
def unit_of(n):
    m = re.match(r"^convoy-ship-([a-f])$", n)
    if m: return m.group(1).upper()
    m = re.match(r"^convoy-tls-ship([a-f])$", n)
    if m: return m.group(1).upper()
    if n == "convoy-submitter-alpha" or n == "convoy-deployer-alpha": return "F"   # alpha relay = ship F
    if n == "convoy-submitter-bravo" or n == "convoy-deployer-bravo": return "B"   # bravo relay = ship B
    if n == "convoy-commander": return "D"                                         # commander rides ship D
    for sw, lead in (("alpha", "a1"), ("bravo", "b1")):
        if n == "convoy-madara-%s" % sw: return lead
        if re.match(r"^convoy-(pathfinder|prover-api|l1-shim)-%s(-1)?$" % sw, n): return lead
    m = re.match(r"^convoy-madara-(alpha|bravo)-([2-5])$", n)        # followers
    if m: return ("a" if m.group(1) == "alpha" else "b") + m.group(2)
    m = re.match(r"^convoy-machine-(alpha|bravo)-([1-5])$", n)       # per-drone signer
    if m: return ("a" if m.group(1) == "alpha" else "b") + m.group(2)
    m = re.match(r"^convoy-tls-node([1-5])(b?)$", n)                 # drone tls sidecars
    if m: return ("b" if m.group(2) else "a") + m.group(1)
    if re.match(r"^convoy-(devops|tls-devops|certificate-authority|deploy-l1|deployer-protocol|deployer-mission)$", n):
        return "DEVOPS"
    return None

_ROLES = [
    (r"^convoy-ship-[a-f]$",            "Besu QBFT validator"),
    (r"^convoy-submitter-",             "ship-side L1 proof submitter"),
    (r"^convoy-commander$",             "commander · opens mission + advance"),
    (r"^convoy-madara-(alpha|bravo)$",  "Starknet sequencer (L2 block producer)"),
    (r"^convoy-madara-(alpha|bravo)-[2-5]$", "follower full-node (syncs the sequencer)"),
    (r"^convoy-pathfinder-",            "archive full-node (L2 RPC)"),
    (r"^convoy-prover-api-",            "Stone STARK prover"),
    (r"^convoy-l1-shim-",               "L1→L2 JSON-RPC shim"),
    (r"^convoy-machine-",               "drone signer (ECDSA key custody)"),
    (r"^convoy-tls-",                   "stunnel mTLS 1.3 edge"),
    (r"^convoy-devops$",                "operator + CA · runs the pipeline"),
    (r"^convoy-deploy-l1$",             "forge · one-shot L1 contract deploy"),
    (r"^convoy-certificate-authority$", "mTLS certificate authority"),
    (r"^convoy-deployer-protocol$",     "L2 convoy_protocol deployer"),
    (r"^convoy-deployer-mission$",      "factory proof-toolkit (hashes)"),
    (r"^convoy-deployer-(alpha|bravo)$", "L2 drone-account provisioner"),
]
def role_of(n):
    for pat, role in _ROLES:
        if re.match(pat, n):
            return role
    return ""
TELEMETRY_DIR = os.path.join(SIM_DIR, "poc1", "game", "telemetry")
PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 8000
BIND = os.environ.get("CONVOY_BIND", "127.0.0.1")   # world container sets 0.0.0.0; host default stays loopback

# ── sensor-contact simulation (the world is the authority on what's out there) ──
P_MIN = 7000                      # contact >= P_MIN == a detection (matches the circuit's spec.p_min)
THREAT_BOXES = {                  # per-scenario threat rects in BIASED E7 (lon+180°, lat+90°); default = none = area-safe
    # "bravo-detection": [(1659500000, 1660500000, 1274500000, 1275500000)],   # example: a contact in the bravo lane (real -14.0°W, 37.5°N)
}
DRONE_RE = re.compile(r"^[A-Za-z0-9_-]{1,32}$")

import glob
RUN_STAT_RE = re.compile(r"(convoy-[\w-]+)=([\d.]+)%/([\d.]+)([KMG])iB")   # name, cpu%, memval, unit

# ── game control bridge: whitelist of (action) → (node regex, script, maxargs) ──
# serve.py holds the host docker socket, so it MUST only run known node scripts
# on known containers — never an arbitrary command. Each game key maps to one
# action here; anything else is rejected before docker is touched.
NODE_RE = re.compile(r"^convoy-[a-z0-9-]{1,40}$")            # any convoy-* container
ARG_RE = re.compile(r"^[A-Za-z0-9_.-]{1,64}$")              # one safe token
ACTIONS = {
    #  action        : (node-name regex,                         in-container script,          max args)
    "open-mission": (re.compile(r"^convoy-commander$"),          "/node/open-mission.sh",      1),
    "register":     (re.compile(r"^convoy-commander$"),          "/node/register.sh",          1),
    "advance":      (re.compile(r"^convoy-commander$"),          "/node/advance.sh",           0),
    "submit":       (re.compile(r"^convoy-machine-(alpha|bravo)-[1-5]$"), "/node/submit_telemetry.sh", 4),
    "scan":         (re.compile(r"^convoy-machine-(alpha|bravo)-[1-5]$"), "/app/append_scan_one.sh",   5),
    "finalize":     (re.compile(r"^convoy-machine-(alpha|bravo)-[1-5]$"), "/app/finalize_telemetry.sh", 2, 1200),
    "prove":        (re.compile(r"^convoy-prover-api-(alpha|bravo)$"),    "/app/prove_now.sh",         1),
    "report":       (re.compile(r"^convoy-submitter-(alpha|bravo)$"),     "/report.sh",                0, 1200),
}


def _mib(v, u):
    v = float(v)
    return v * 1024.0 if u == "G" else (v / 1024.0 if u == "K" else v)

def _ts(line):
    m = re.match(r'(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d+)?)', line)
    if not m:
        return None
    s = m.group(1)
    if '.' in s:
        h, fr = s.split('.'); s = h + '.' + fr[:6]
    try:
        return datetime.datetime.fromisoformat(s)
    except ValueError:
        return None

def _prove_times(run_dir):
    kv = {}
    sp = os.path.join(run_dir, "prove_splits.txt")
    if os.path.exists(sp):
        with open(sp, encoding="utf-8", errors="replace") as f:
            for line in f:
                p = line.split()
                if len(p) >= 2 and p[1].lstrip("-").isdigit():
                    kv[p[0]] = int(p[1])
    out, felts = {}, None
    for sw in ("alpha", "bravo"):
        d = {}
        if sw + "_start" in kv and sw + "_end" in kv:
            d["total"] = kv[sw + "_end"] - kv[sw + "_start"]      # end-to-end (fetch→L1)
        # after — prefer the timestamped .t.log (both provers have it); fall back for old runs
        lp = os.path.join(run_dir, "prover-%s.t.log" % sw)
        if not os.path.exists(lp):
            lp = os.path.join(run_dir, "prover-%s.log" % sw)
        if os.path.exists(lp):
            t2b = t4 = None
            with open(lp, encoding="utf-8", errors="replace") as f:
                for line in f:
                    if felts is None and "felts" in line:
                        m = re.search(r"code size:\s*(\d+)\s*felts", line)
                        if m: felts = int(m.group(1))
                    if "proof bytes" in line:
                        m = re.search(r"proof bytes:\s*(\d+)", line)
                        if m: d["proofKB"] = round(int(m.group(1)) / 1024)
                    if t2b is None and "Step 2b" in line: t2b = _ts(line)
                    elif t4 is None and "Step 4" in line: t4 = _ts(line)
            if t2b and t4:
                d["stone"] = round((t4 - t2b).total_seconds())     # true Stone-prove (needs -t)
        if d:
            out[sw] = d
    if felts is not None:
        out["felts"] = felts
    return out


class Handler(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *a, **k):
        super().__init__(*a, directory=SIM_DIR, **k)

    def _send_json(self, obj, code=200):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        p = self.path.split("?")[0]
        if p == "/api/run-stats":
            try:
                return self._run_stats()
            except Exception as e:  # noqa: BLE001
                return self.send_error(500, "stats read failed: %s" % e)
        if p == "/api/node-log":
            try:
                return self._node_log()
            except Exception as e:  # noqa: BLE001
                return self.send_error(500, "log read failed: %s" % e)
        if p == "/api/stream":
            try:
                return self._stream_logs()
            except Exception as e:  # noqa: BLE001
                return self.send_error(500, "stream failed: %s" % e)
        if p == "/api/status":
            try:
                return self._status()
            except Exception as e:  # noqa: BLE001
                return self.send_error(500, "status failed: %s" % e)
        if p == "/api/containers":
            try:
                return self._containers()
            except Exception as e:  # noqa: BLE001
                return self.send_error(500, "containers failed: %s" % e)
        if p == "/api/bringup":
            try:
                return self._bringup()
            except Exception as e:  # noqa: BLE001
                return self.send_error(500, "bringup failed: %s" % e)
        if p == "/api/teardown":
            try:
                return self._teardown()
            except Exception as e:  # noqa: BLE001
                return self.send_error(500, "teardown failed: %s" % e)
        if p == "/api/scan":
            try:
                return self._scan()
            except Exception as e:  # noqa: BLE001
                return self.send_error(500, "scan failed: %s" % e)
        if p == "/api/job":
            from urllib.parse import urlparse, parse_qs
            key = (parse_qs(urlparse(self.path).query).get("key") or [""])[0]
            with JOBS_LOCK:
                j = JOBS.get(key)
            return self._send_json(j or {"status": "unknown"})
        return super().do_GET()

    # ── tear the convoy down (DEVOPS/teardown.sh all), streamed SSE ──────────
    def _teardown(self):
        if not BRINGUP_LOCK.acquire(blocking=False):
            return self.send_error(409, "a bring-up or teardown is already running")
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Connection", "keep-alive")
        self.end_headers()
        def emit(kind, line):
            pre = ("event: %s\n" % kind) if kind else ""
            self.wfile.write((pre + "data: " + line + "\n\n").encode("utf-8"))
            self.wfile.flush()
        try:
            emit("", "[teardown] clearing the convoy (containers + volumes)…")
            proc = subprocess.Popen(["bash", "DEVOPS/teardown.sh", "all"],
                                    cwd=REPO_ROOT, env=dict(os.environ),
                                    stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
            for raw in iter(proc.stdout.readline, b""):
                emit("", raw.decode("utf-8", "replace").rstrip("\n"))
            proc.wait()
            emit("done" if proc.returncode == 0 else "error",
                 "down" if proc.returncode == 0 else "teardown failed (exit %s)" % proc.returncode)
        except (BrokenPipeError, ConnectionResetError):
            pass
        finally:
            BRINGUP_LOCK.release()

    # ── is the convoy provisioned? (frontend sets the factory button state) ──
    def _status(self):
        def running(name):
            r = subprocess.run(["docker", "ps", "--format", "{{.Names}}",
                                "-f", "name=^%s$" % name], capture_output=True, text=True)
            return name in r.stdout.split()
        return self._send_json({"commander": running("convoy-commander"),
                                "devops": running("convoy-devops")})

    # ── a unit's REAL running containers, straight from `docker ps` ──────────
    def _containers(self):
        from urllib.parse import urlparse, parse_qs
        unit = (parse_qs(urlparse(self.path).query).get("unit") or [""])[0]
        if not re.match(r"^[A-Za-z0-9]{1,6}$", unit):
            return self.send_error(400, "bad unit")
        r = subprocess.run(["docker", "ps", "--format", "{{.Names}}"],
                           capture_output=True, text=True)
        out = []
        for n in sorted(x for x in r.stdout.split() if x.startswith("convoy-")):
            if unit_of(n) == unit:
                out.append({"name": n, "role": role_of(n)})
        return self._send_json({"unit": unit, "containers": out})

    # ── the FACTORY button: run the real bring-up (teardown + game-mode
    #    script0 → convoy-devops → orchestrate through register), streamed SSE ──
    def _bringup(self):
        if not BRINGUP_LOCK.acquire(blocking=False):
            return self.send_error(409, "a bring-up is already running")
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Connection", "keep-alive")
        self.end_headers()

        def emit(kind, line):
            pre = ("event: %s\n" % kind) if kind else ""
            self.wfile.write((pre + "data: " + line + "\n\n").encode("utf-8"))
            self.wfile.flush()

        env = dict(os.environ, CONVOY_GAME_MODE="1",
                   CONVOY_SCENARIO=os.environ.get("CONVOY_SCENARIO", "area-safe"))
        try:
            emit("", "[factory] clearing any prior convoy (teardown)…")
            td = subprocess.Popen(["bash", "DEVOPS/teardown.sh", "all"],
                                  cwd=REPO_ROOT, env=env,
                                  stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
            for raw in iter(td.stdout.readline, b""):
                emit("", raw.decode("utf-8", "replace").rstrip("\n"))
            td.wait()

            emit("", "[factory] provisioning keys, contracts & missions at the DEVOPS node…")
            up = subprocess.Popen(["bash", "SIMULATOR/poc1/demo/scripts/script0_devops.sh"],
                                  cwd=REPO_ROOT, env=env,
                                  stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
            for raw in iter(up.stdout.readline, b""):
                emit("", raw.decode("utf-8", "replace").rstrip("\n"))
            up.wait()
            if up.returncode == 0:
                emit("done", "provisioned")
            else:
                emit("error", "bring-up failed (exit %s)" % up.returncode)
        except (BrokenPipeError, ConnectionResetError):
            pass                                   # browser closed the EventSource
        finally:
            BRINGUP_LOCK.release()

    # ── live container logs: `docker logs -f <node>` streamed as SSE ──────────
    def _stream_logs(self):
        from urllib.parse import urlparse, parse_qs
        q = parse_qs(urlparse(self.path).query)
        name = (q.get("name") or [""])[0]
        tail = (q.get("tail") or ["40"])[0]
        if not NODE_RE.match(name):
            return self.send_error(400, "bad node name")
        if not re.match(r"^\d{1,5}$", tail):
            tail = "40"
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Connection", "keep-alive")
        self.end_headers()
        proc = subprocess.Popen(
            ["docker", "logs", "-f", "--tail", tail, name],
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
        )
        try:
            for raw in iter(proc.stdout.readline, b""):
                line = raw.decode("utf-8", "replace").rstrip("\n")
                self.wfile.write(("data: " + line + "\n\n").encode("utf-8"))
                self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError):
            pass                                   # browser closed the EventSource
        finally:
            proc.terminate()
            try:
                proc.wait(timeout=5)
            except Exception:  # noqa: BLE001
                proc.kill()

    def _node_log(self):
        from urllib.parse import urlparse, parse_qs
        name = (parse_qs(urlparse(self.path).query).get("name") or [""])[0]
        if not re.match(r"^convoy-[a-z0-9-]{1,40}$", name):
            return self.send_error(400, "bad node name")
        runs = sorted(glob.glob(os.path.join(SIM_DIR, "poc1", "demo", "runs", "metrics-*", "logs", name + ".log")))
        body = b"(no captured log for this node)"
        if runs:
            with open(runs[-1], "rb") as f:
                body = f.read()
        self.send_response(200)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _run_stats(self):
        empty = {"t": [], "dur": 0, "containers": {}, "phases": []}
        runs = sorted(glob.glob(os.path.join(SIM_DIR, "poc1", "demo", "runs", "metrics-*", "stats.log")))
        if not runs:
            return self._send_json(empty)
        path = runs[-1]
        marks, pf = [], os.path.join(os.path.dirname(path), "phases.txt")
        if os.path.exists(pf):
            with open(pf, encoding="utf-8", errors="replace") as f:
                for line in f:
                    p = line.split()
                    if len(p) >= 2 and p[1].isdigit():
                        marks.append([p[0], int(p[1])])
            marks.sort(key=lambda m: m[1])
        win0 = marks[0][1] if marks else None
        win1 = marks[-1][1] if marks else None
        times, series = [], {}
        with open(path, encoding="utf-8", errors="replace") as f:
            for line in f:
                sp = line.split(None, 1)
                if len(sp) < 2 or not sp[0].isdigit():
                    continue
                t = int(sp[0])
                if win0 is not None and (t < win0 or t > win1):
                    continue
                times.append(t)
                for m in RUN_STAT_RE.finditer(sp[1]):
                    s = series.setdefault(m.group(1), {"cpu": [], "mem": []})
                    s["cpu"].append(round(float(m.group(2)), 1))
                    s["mem"].append(round(_mib(m.group(3), m.group(4)), 1))
        if not times:
            return self._send_json(empty)
        t0, rel = times[0], [t - times[0] for t in times]
        phases = []
        for k, (name, ep) in enumerate(marks):
            if name == "end":
                continue
            t1 = marks[k + 1][1] - t0 if k + 1 < len(marks) else rel[-1]
            phases.append({"name": name, "t0": max(0, ep - t0), "t1": max(0, t1)})
        return self._send_json({
            "run": os.path.basename(os.path.dirname(path)),
            "t": rel, "dur": rel[-1], "containers": series, "phases": phases,
            "prove": _prove_times(os.path.dirname(path)),
        })

    # ── simulate the sensor contact at a scanned cell (world = authority) ────
    def _scan(self):
        from urllib.parse import urlparse, parse_qs
        q = parse_qs(urlparse(self.path).query)
        drone = (q.get("drone") or [""])[0]
        try:
            x = int((q.get("lon_e7") or ["0"])[0])      # biased E7 (lon + 180°)
            y = int((q.get("lat_e7") or ["0"])[0])
        except ValueError:
            return self.send_error(400, "lon_e7/lat_e7 must be integers")
        scenario = os.environ.get("CONVOY_SCENARIO", "area-safe")
        threat = False
        for (x0, x1, y0, y1) in THREAT_BOXES.get(scenario, []):
            if x0 <= x <= x1 and y0 <= y <= y1:
                threat = True; break
        if threat:
            p_contact = random.randint(P_MIN, 9500)        # a real contact -> detection
        else:
            p_contact = random.randint(500, P_MIN - 500)   # benign ocean clutter (< p_min)
        return self._send_json({"drone": drone, "lon_e7": x, "lat_e7": y,
                                "p_contact": p_contact, "p_min": P_MIN, "threat": threat})

    def do_POST(self):
        if self.path == "/api/exec":
            try:
                return self._exec_node()
            except Exception as e:  # noqa: BLE001
                return self.send_error(500, "exec failed: %s" % e)
        m = re.match(r"^/api/telemetry/([^/?#]+)$", self.path)
        if not m:
            self.send_error(404, "unknown endpoint")
            return
        drone = m.group(1)
        if not DRONE_RE.match(drone):
            self.send_error(400, "bad drone id")
            return
        try:
            length = int(self.headers.get("Content-Length", 0))
            data = json.loads(self.rfile.read(length) or b"{}")
        except Exception as e:  # noqa: BLE001
            self.send_error(400, "invalid json: %s" % e)
            return

        out_dir = os.path.join(TELEMETRY_DIR, drone)
        os.makedirs(out_dir, exist_ok=True)
        out_path = os.path.join(out_dir, "%s_telemetry.json" % drone)
        with open(out_path, "w", encoding="utf-8") as f:
            json.dump(data, f, indent=2)
            f.write("\n")

        rel = os.path.relpath(out_path, SIM_DIR).replace("\\", "/")
        body = json.dumps({"ok": True, "path": rel, "count": len(data.get("samples", []))}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    # ── game control: run ONE whitelisted node script via docker exec ─────────
    def _exec_node(self):
        try:
            length = int(self.headers.get("Content-Length", 0))
            req = json.loads(self.rfile.read(length) or b"{}")
        except Exception as e:  # noqa: BLE001
            return self.send_error(400, "invalid json: %s" % e)
        node = str(req.get("node", ""))
        action = str(req.get("action", ""))
        args = req.get("args", []) or []
        spec = ACTIONS.get(action)
        if not spec:
            return self.send_error(400, "unknown action")
        node_re, script, maxargs = spec[0], spec[1], spec[2]
        tmo = spec[3] if len(spec) > 3 else 180
        if not NODE_RE.match(node) or not node_re.match(node):
            return self.send_error(400, "node not allowed for this action")
        if (not isinstance(args, list) or len(args) > maxargs
                or any(not ARG_RE.match(str(a)) for a in args)):
            return self.send_error(400, "bad args")
        cmd = ["docker", "exec", node, "sh", script] + [str(a) for a in args]
        if action in ASYNC_ACTIONS:                          # long action → detach, don't hold this HTTP thread
            key = "%s:%s" % (action, node)
            with JOBS_LOCK:
                cur = JOBS.get(key)
                if not cur or cur.get("status") == "done":
                    JOBS[key] = {"status": "running", "ok": None, "code": None, "out": ""}
                    threading.Thread(target=_run_job, args=(key, cmd, tmo), daemon=True).start()
            return self._send_json({"ok": True, "async": True, "job": key, "out": "started"})
        try:
            r = subprocess.run(cmd, capture_output=True, text=True, timeout=tmo)
        except subprocess.TimeoutExpired:
            return self._send_json({"ok": False, "code": -1, "out": "exec timed out"}, code=504)
        return self._send_json({
            "ok": r.returncode == 0, "code": r.returncode,
            "out": (r.stdout or "") + (r.stderr or ""),
            "cmd": "docker exec %s sh %s %s" % (node, script, " ".join(str(a) for a in args)),
        })

    def end_headers(self):
        self.send_header("Cache-Control", "no-store")
        super().end_headers()


class Server(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True


if __name__ == "__main__":
    with Server((BIND, PORT), Handler) as httpd:
        print("SIMULATOR world  -> http://localhost:%d   (serving %s)" % (PORT, SIM_DIR))
        print("telemetry writes  -> %s%s<drone>%s<drone>_telemetry.json" % (TELEMETRY_DIR, os.sep, os.sep))
        print("game bridge       -> POST /api/exec  ·  GET /api/stream?name=convoy-…")
        try:
            httpd.serve_forever()
        except KeyboardInterrupt:
            print("\nbye")
