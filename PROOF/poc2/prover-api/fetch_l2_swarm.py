#!/usr/bin/env python3
"""
fetch_l2_swarm.py (PoC2/RoE) — pull the kill-chain records out of roe_protocol on
Madara and build the COMPLETE program_input.json roe_verify.cairo consumes.

Everything the proof needs is read from L2 (the witness comes from the chain):
  RoE spec + geometry   get_mission                         (once)
  track records         n_tracks / get_track
  intercept point       get_intercept
  BDA point             get_bda
  node pubkeys          get_pubkey (detector/leader/interceptor)
  node signatures       get_track_sig / get_classify_sig /
                        get_engage_sig / get_bda_sig

Each node signs its own record AT SUBMIT TIME (script6) and the signature +
nonce are stored on L2, so this fetch is pure read — there is NO prove-time
signing round. roe_verify.cairo re-derives each signed message from the fetched
fields and verifies the fetched ECDSA signatures in-circuit.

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

    # per-track detector signatures (stored on L2 at submit)
    t_nonce, t_sig_r, t_sig_s = [], [], []
    for seq in range(n):
        nn, rr, ss = starkli_call(RPC, C, "get_track_sig", [str(pid), str(seq)])[:3]
        t_nonce.append(nn); t_sig_r.append(rr); t_sig_s.append(ss)

    ix, iy = starkli_call(RPC, C, "get_intercept", [str(pid)])[:2]
    bx, by = starkli_call(RPC, C, "get_bda", [str(pid)])[:2]

    # node pubkeys + the leader/interceptor/bda signatures (all from L2)
    det_pk    = starkli_call(RPC, C, "get_pubkey", [str(pid), "1"])[0]
    leader_pk = starkli_call(RPC, C, "get_pubkey", [str(pid), "2"])[0]
    int_pk    = starkli_call(RPC, C, "get_pubkey", [str(pid), "3"])[0]
    l_nonce, l_r, l_s = starkli_call(RPC, C, "get_classify_sig", [str(pid)])[:3]
    e_nonce, e_r, e_s = starkli_call(RPC, C, "get_engage_sig",   [str(pid)])[:3]
    b_nonce, b_r, b_s = starkli_call(RPC, C, "get_bda_sig",      [str(pid)])[:3]
    print(f"[fetch] procedure {pid}: {n} tracks, intercept=({ix},{iy}), bda=({bx},{by}) — sigs from L2")

    out = {
        "_source":        "L2 (Madara) — roe_protocol kill-chain records + signatures via starkli",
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
        "tracks":         {"cx": cx, "cy": cy, "closing": cl, "iff": iff, "ts": ts,
                           "t_nonce": t_nonce, "t_sig_r": t_sig_r, "t_sig_s": t_sig_s},
        "intercept_x":    ix,
        "intercept_y":    iy,
        "bda_x":          bx,
        "bda_y":          by,
        "det_pubkey":     det_pk,
        "leader_pubkey":  leader_pk,
        "int_pubkey":     int_pk,
        "leader_nonce":   l_nonce, "leader_sig_r": l_r, "leader_sig_s": l_s,
        "int_nonce":      e_nonce, "int_sig_r":    e_r, "int_sig_s":    e_s,
        "bda_nonce":      b_nonce, "bda_sig_r":    b_r, "bda_sig_s":    b_s,
    }
    json.dump(out, open(args.output, "w"), indent=2)
    print(f"[fetch] wrote {args.output} (complete — tracks + sigs; no prove-time signing)")
    return 0


if __name__ == "__main__":
    sys.exit(main())