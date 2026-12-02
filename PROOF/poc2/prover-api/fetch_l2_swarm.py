#!/usr/bin/env python3
"""
fetch_l2_swarm.py (PoC2/RoE) — pull the kill-chain records out of roe_protocol on
Madara and build the base program_input.json roe_verify.cairo consumes.

Read from L2 (the witness comes from the chain):
  RoE spec + geometry   get_mission            (once)
  track records         n_tracks / get_track
  intercept point       get_intercept
  BDA point             get_bda
The node signatures/nonces/pubkeys are NOT on L2 — they are appended by the
prove-time signing round (sign_roe.py in each node machine; see script7).

Usage (inside the prover image — it has starkli):
    python3 fetch_l2_swarm.py --rpc http://convoy-madara-roe:9944/rpc/v0.8.1 \
        --contract 0x... --procedure_id 1 --output /proofs/program_input.json
"""
from __future__ import annotations
import argparse, json, shutil, subprocess, sys


def starkli_call(rpc, contract, method, args):
    cmd = ["starkli", "call", "--rpc", rpc, contract, method, *args]
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode != 0:
        raise SystemExit(f"[fetch] starkli call {method} failed: {r.stderr.strip()}")
    out = r.stdout.strip().replace("[", "").replace("]", "").replace('"', '')
    felts = [t.strip() for t in out.replace(",", "\n").splitlines() if t.strip()]
    return [int(f, 16) for f in felts]


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--rpc", required=True, help="Madara/Pathfinder RPC incl /rpc/vX_Y")
    ap.add_argument("--contract", required=True)
    ap.add_argument("--procedure_id", type=int, required=True)
    ap.add_argument("--output", required=True)
    args = ap.parse_args()

    if not shutil.which("starkli"):
        raise SystemExit("[fetch] starkli not on PATH")

    pid, C, RPC = args.procedure_id, args.contract, args.rpc

    # RoeSpec (Serde order, 11 felts; see lib.cairo / RoeRegistry.sol):
    #  [0]mission_id [1]swarm_id [2]asset_x [3]asset_y [4]excl_radius [5]det_radius
    #  [6]closing_min [7]iff_required [8]n_nodes [9]min_tracks [10]intercept_tol
    spec = starkli_call(RPC, C, "get_mission", [str(pid)])
    asset_x, asset_y, excl_radius = spec[2], spec[3], spec[4]
    closing_min, iff_required, min_tracks, intercept_tol = spec[6], spec[7], spec[9], spec[10]

    n = starkli_call(RPC, C, "n_tracks", [str(pid)])[0]
    if n == 0:
        raise SystemExit(f"[fetch] no tracks on L2 for procedure {pid} — run script6 first")

    cx, cy, cl, iff, ts = [], [], [], [], []
    for seq in range(n):
        a, b, c, d, e = starkli_call(RPC, C, "get_track", [str(pid), str(seq)])[:5]
        cx.append(a); cy.append(b); cl.append(c); iff.append(d); ts.append(e)

    ix, iy = starkli_call(RPC, C, "get_intercept", [str(pid)])[:2]
    bx, by = starkli_call(RPC, C, "get_bda", [str(pid)])[:2]
    print(f"[fetch] procedure {pid}: {n} tracks, intercept=({ix},{iy}), bda=({bx},{by})")

    out = {
        "_source":        "L2 (Madara) — roe_protocol kill-chain records via starkli",
        "_contract":      C,
        "procedure_id":   pid,
        "asset_x":        asset_x,
        "asset_y":        asset_y,
        "excl_radius":    excl_radius,
        "closing_min":    closing_min,
        "iff_required":   iff_required,
        "min_tracks":     min_tracks,
        "intercept_tol":  intercept_tol,
        "n_tracks":       n,
        "tracks":         {"cx": cx, "cy": cy, "closing": cl, "iff": iff, "ts": ts},
        "intercept_x":    ix,
        "intercept_y":    iy,
        "bda_x":          bx,
        "bda_y":          by,
        # det_/leader_/int_ {nonce,pubkey,sig_r,sig_s} appended by script7's signing round.
    }
    json.dump(out, open(args.output, "w"), indent=2)
    print(f"[fetch] wrote {args.output} (base; signatures pending)")
    return 0


if __name__ == "__main__":
    sys.exit(main())