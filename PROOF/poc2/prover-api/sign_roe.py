#!/usr/bin/env python3
"""
sign_roe.py — node-side signing for the RoE kill-chain proof (prove-time).

Each signing node runs this IN ITS OWN MACHINE (key never leaves). It computes
the role's Pedersen message EXACTLY as roe_verify.cairo, signs it with the node's
STARK-curve key (decrypted from its starkli keystore), and emits the role's
{<pfx>_nonce, <pfx>_pubkey, <pfx>_sig_r, <pfx>_sig_s} as JSON.

Messages (match roe_verify.cairo, independent per node over tracks_hash):
  tracks_hash  = fold over tracks (cx,cy,closing,iff,ts), acc0=0
  detector:    H_det = P(P(P(tracks_hash, bda_x), bda_y), nonce)       pfx=det
  leader:      H_led = P(tracks_hash, nonce)                           pfx=leader
  interceptor: H_int = P(P(P(tracks_hash, intercept_x), intercept_y), nonce)  pfx=int
"""
from __future__ import annotations
import argparse, json, secrets, subprocess, sys

from starkware.crypto.signature.fast_pedersen_hash import pedersen_hash
from starkware.crypto.signature.signature import sign, private_to_stark_key

BOUND = 2 ** 251  # STARK ECDSA message must fit in 251 bits


def tracks_hash(tr: dict) -> int:
    acc = 0
    for cx, cy, cl, iff, ts in zip(tr["cx"], tr["cy"], tr["closing"], tr["iff"], tr["ts"]):
        acc = pedersen_hash(acc, int(cx))
        acc = pedersen_hash(acc, int(cy))
        acc = pedersen_hash(acc, int(cl))
        acc = pedersen_hash(acc, int(iff))
        acc = pedersen_hash(acc, int(ts))
    return acc


def message(role: str, th: int, pin: dict, nonce: int) -> int:
    if role == "detector":
        h = pedersen_hash(th, int(pin["bda_x"]))
        h = pedersen_hash(h, int(pin["bda_y"]))
        return pedersen_hash(h, nonce)
    if role == "leader":
        return pedersen_hash(th, nonce)
    if role == "interceptor":
        h = pedersen_hash(th, int(pin["intercept_x"]))
        h = pedersen_hash(h, int(pin["intercept_y"]))
        return pedersen_hash(h, nonce)
    raise SystemExit(f"[sign] bad role {role}")


def keystore_private_key(keystore: str, password: str) -> int:
    out = subprocess.run(
        ["starkli", "signer", "keystore", "inspect-private",
         "--raw", "--password", password, keystore],
        capture_output=True, text=True,
    )
    if out.returncode != 0:
        raise SystemExit(f"[sign] starkli inspect-private failed: {out.stderr.strip()}")
    return int(out.stdout.strip().splitlines()[-1].strip(), 16)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--role", required=True, choices=["detector", "leader", "interceptor"])
    ap.add_argument("--input", required=True, help="base program_input.json (tracks, bda, intercept)")
    ap.add_argument("--keystore", required=True)
    ap.add_argument("--password", default="convoy")
    ap.add_argument("--nonce", help="felt (dec or 0x); default = fresh random")
    args = ap.parse_args()

    pin = json.load(open(args.input))
    th = tracks_hash(pin["tracks"])
    priv = keystore_private_key(args.keystore, args.password)
    pub = private_to_stark_key(priv)

    if args.nonce is not None:
        nonce = int(args.nonce, 0)
        H = message(args.role, th, pin, nonce)
        if H >= BOUND:
            raise SystemExit("[sign] supplied --nonce yields H >= 2**251; drop --nonce")
    else:
        while True:
            nonce = secrets.randbelow(BOUND)
            H = message(args.role, th, pin, nonce)
            if H < BOUND:
                break

    r, s = sign(msg_hash=H, priv_key=priv)
    pfx = {"detector": "det", "leader": "leader", "interceptor": "int"}[args.role]
    print(json.dumps({f"{pfx}_nonce": nonce, f"{pfx}_pubkey": pub, f"{pfx}_sig_r": r, f"{pfx}_sig_s": s}))
    return 0


if __name__ == "__main__":
    sys.exit(main())