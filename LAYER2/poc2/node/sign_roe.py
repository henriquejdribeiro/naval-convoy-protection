#!/usr/bin/env python3
"""
sign_roe.py — node-side signer for the RoE kill chain (SUBMIT-time).

Each node runs this IN ITS OWN MACHINE (key never leaves) as part of its submit
tx. It signs a Pedersen chain over the record's own fields + a fresh nonce, and
emits the calldata tail  "<nonce> <sig_r> <sig_s>"  for that L2 call. The signed
value is stored on L2; the prover later FETCHES it (no prove-time signing round).

  message = chain(f1..fk, nonce):  acc=0; for f: acc=P(acc,f); acc=P(acc,nonce)

The field order per record is fixed by the caller (script6) and re-checked in
roe_verify.cairo:
  track       cx cy closing iff ts
  classify    mission_id
  engage      intercept_x intercept_y
  bda         bda_x bda_y
"""
from __future__ import annotations
import argparse, json, secrets, subprocess, sys

from starkware.crypto.signature.fast_pedersen_hash import pedersen_hash
from starkware.crypto.signature.signature import sign, private_to_stark_key

BOUND = 2 ** 251  # STARK ECDSA message must fit in 251 bits


def chain(fields: list[int], nonce: int) -> int:
    acc = 0
    for f in fields:
        acc = pedersen_hash(acc, int(f))
    return pedersen_hash(acc, nonce)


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
    ap.add_argument("--fields", required=True,
                    help="space-separated felts to sign, record field order (dec or 0x)")
    ap.add_argument("--keystore", required=True)
    ap.add_argument("--password", default="convoy")
    ap.add_argument("--nonce", help="felt (dec or 0x); default = fresh random")
    ap.add_argument("--role", default="", help="label only (logging)")
    ap.add_argument("--emit-calldata", action="store_true",
                    help="print 'nonce sig_r sig_s' (default prints JSON)")
    args = ap.parse_args()

    fields = [int(x, 0) for x in args.fields.split()]
    priv = keystore_private_key(args.keystore, args.password)
    pub = private_to_stark_key(priv)

    if args.nonce is not None:
        nonce = int(args.nonce, 0)
        H = chain(fields, nonce)
        if H >= BOUND:
            raise SystemExit("[sign] supplied --nonce yields H >= 2**251; drop --nonce")
    else:
        while True:
            nonce = secrets.randbelow(BOUND)
            H = chain(fields, nonce)
            if H < BOUND:
                break

    r, s = sign(msg_hash=H, priv_key=priv)
    if args.emit_calldata:
        print(f"{nonce} {r} {s}")
    else:
        print(json.dumps({"role": args.role, "pubkey": pub, "nonce": nonce, "sig_r": r, "sig_s": s}))
    return 0


if __name__ == "__main__":
    sys.exit(main())