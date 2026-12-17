#!/usr/bin/env python3
# submit-receiver.py — ship-side proof-submission receiver.
# Runs on the relay ship (F=alpha, B=bravo). Accepts a tar bundle
# (evm_proof.json + fact_topologies.json + safe_area_verify.json) pushed by
# this swarm's leader over mTLS, then runs the convoy-submitter CLI with THIS
# ship's relay key (PRIVATE_KEY) against the LOCAL L1 node (URL). The relay
# key never leaves the ship. Submits are serialised (one at a time) so the
# relay signer's nonce stays monotonic.
#
# GAME MODE (CONVOY_GAME_MODE=1): the ship is the custodian. /submit RECEIVES
# and HOLDS the proof (no L1 submit); the human on the bridge later presses R,
# which pokes /report → the ship submits the held proof to L1. The reply to a
# held /submit still ends with "[submitter] DONE." so the prover's delivery
# check passes (delivery succeeded; the L1 submit is deferred to R).
import os, io, sys, time, tarfile, threading, subprocess
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT     = int(os.environ.get("RECEIVER_PORT", "9000"))
ARCHIVE  = os.environ.get("RECEIVER_ARCHIVE_DIR", "/submissions")
EXPECT   = {"evm_proof.json", "fact_topologies.json", "safe_area_verify.json"}
VERIFIER = os.environ.get("CONVOY_VERIFIER_ADDR") or os.environ.get("VERIFIER_ADDR", "")
GAME     = os.environ.get("CONVOY_GAME_MODE", "0") == "1"
PENDING  = os.path.join(ARCHIVE, "pending")        # game mode: path of the held bundle
REQUIRED = ["URL", "PRIVATE_KEY", "GPS_STATEMENT_VERIFIER_ADDR",
            "MERKLE_STATEMENT_CONTRACT_ADDR", "FRI_STATEMENT_CONTRACT_ADDR",
            "MEMORY_PAGE_FACT_REGISTRY_ADDR"]
_LOCK = threading.Lock()          # one signer → one in-flight submit

def _safe_extract(blob, dest):
    with tarfile.open(fileobj=io.BytesIO(blob), mode="r:*") as tf:
        for m in tf.getmembers():
            name = os.path.basename(m.name)        # strip any path (no traversal)
            if name in EXPECT and m.isfile():
                m.name = name
                tf.extract(m, dest)
    return EXPECT - set(os.listdir(dest))

def _submit(work):
    """Run convoy-submitter on an extracted bundle dir. Returns (ok, log)."""
    env = dict(os.environ)
    env.update({
        "ANNOTATED_PROOF":       os.path.join(work, "evm_proof.json"),
        "FACT_TOPOLOGIES":       os.path.join(work, "fact_topologies.json"),
        "SAFE_AREA_VERIFY_JSON": os.path.join(work, "safe_area_verify.json"),
        "CONVOY_VERIFIER_ADDR":  VERIFIER,
    })
    print(f"[receiver] convoy-submitter → {env['URL']}  ({work})", flush=True)
    with _LOCK:                                   # serialise: protect nonce
        p = subprocess.run(["convoy-submitter"], env=env,
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    log = p.stdout.decode(errors="replace")
    open(os.path.join(work, "submit_log.txt"), "w").write(log)
    ok = p.returncode == 0 and "[submitter] DONE." in log
    return ok, log

class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def _reply(self, code, body):
        b = body.encode() if isinstance(body, str) else body
        self.send_response(code); self.send_header("Content-Type", "text/plain")
        self.send_header("Content-Length", str(len(b))); self.end_headers()
        self.wfile.write(b)

    def do_POST(self):
        path = self.path.split("?")[0]
        if path == "/submit":  return self._recv()
        if path == "/report":  return self._report()
        return self._reply(404, "not found\n")

    def _recv(self):
        tag   = self.headers.get("X-Convoy-Tag", "run")
        swarm = self.headers.get("X-Convoy-Swarm", os.environ.get("SWARM", "?"))
        blob  = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        work  = os.path.join(ARCHIVE, f"{swarm}-{tag}-{time.strftime('%Y%m%d-%H%M%S')}")
        os.makedirs(work, exist_ok=True)
        try:
            missing = _safe_extract(blob, work)
        except Exception as e:
            return self._reply(400, f"[receiver] bad bundle: {e}\n")
        if missing:
            return self._reply(400, f"[receiver] missing from bundle: {sorted(missing)}\n")
        if GAME:
            with open(PENDING, "w") as f: f.write(work)
            print(f"[receiver] {swarm}/{tag}: HELD proof {work} — awaiting R (report) from the bridge", flush=True)
            # delivery succeeded; end with the sentinel the prover greps for.
            return self._reply(200,
                f"[receiver] proof received and HELD on the ship (game mode) — press R to submit to L1\n"
                f"[submitter] DONE.\n")
        ok, log = _submit(work)
        return self._reply(200 if ok else 500, log)

    def _report(self):
        if not os.path.exists(PENDING):
            return self._reply(409, "[receiver] no held proof to report — prove this swarm first (P)\n")
        work = open(PENDING).read().strip()
        if not work or not os.path.isdir(work):
            return self._reply(409, "[receiver] held proof is missing on disk — re-prove (P)\n")
        print(f"[receiver] REPORT order received — submitting {work} to L1", flush=True)
        ok, log = _submit(work)
        if ok:
            try: os.remove(PENDING)
            except OSError: pass
        return self._reply(200 if ok else 500, log)

    def log_message(self, *a):  # quiet
        pass

def main():
    miss = [v for v in REQUIRED if not os.environ.get(v)]
    if miss:  print(f"[receiver] FATAL missing env: {miss}", file=sys.stderr); sys.exit(2)
    if not VERIFIER:  print("[receiver] FATAL need CONVOY_VERIFIER_ADDR or VERIFIER_ADDR", file=sys.stderr); sys.exit(2)
    os.makedirs(ARCHIVE, exist_ok=True)
    mode = "GAME (hold proof; submit on R)" if GAME else "auto (submit on receive)"
    print(f"[receiver] ship-side submitter on :{PORT} → {os.environ['URL']}  [{mode}]", flush=True)
    ThreadingHTTPServer(("0.0.0.0", PORT), H).serve_forever()

if __name__ == "__main__":
    main()
