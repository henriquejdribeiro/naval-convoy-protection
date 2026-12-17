#!/bin/sh
# report.sh — GAME. R-press on the relay ship (F=alpha, B=bravo): order THIS
# ship's receiver to submit the proof it is HOLDING to L1 (StarkWare GPS verify
# + registerSwarmProof), signed with the ship's own relay key. Blocks until the
# submit finishes and echoes the submitter log back (so the game panel sees it).
python3 - <<'PY'
import sys, urllib.request, urllib.error
req = urllib.request.Request("http://127.0.0.1:9000/report", method="POST")
try:
    r = urllib.request.urlopen(req, timeout=1200)
    body, code = r.read().decode(errors="replace"), r.getcode()
except urllib.error.HTTPError as e:
    body, code = e.read().decode(errors="replace"), e.code
except Exception as e:
    print("[report] could not reach the ship receiver:", e); sys.exit(1)
print(body)
sys.exit(0 if code == 200 else 1)
PY
