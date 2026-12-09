#!/usr/bin/env python3
# ============================================================================
# convoy mTLS CA SIGNING SERVICE — the devops FACTORY as a trust anchor.
#
# This is the ONLY component that holds ca.key. It performs NO node actions; it
# waits for a node to present a CSR and returns a signed certificate. The CA —
# not the requester — decides the certificate's extensions (SAN + mTLS EKU),
# derived from the validated CN, so a node cannot mint itself a false identity.
#
#   GET  /healthz  -> "ok"
#   GET  /ca.crt   -> the PUBLIC CA certificate (trust anchor, for pinning)
#   POST /sign     -> body: a PEM CSR ; returns: the signed PEM certificate
#
# Vault mounted read-only at /vault (ca.key, ca.crt). Stdlib only + openssl CLI;
# ca.key never leaves this process's container.
# ============================================================================
import os, re, subprocess, tempfile
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

VAULT  = os.environ.get("VAULT_DIR", "/vault")
CA_KEY = os.path.join(VAULT, "ca.key")
CA_CRT = os.path.join(VAULT, "ca.crt")
PORT   = int(os.environ.get("PORT", "8888"))
DAYS   = os.environ.get("CERT_DAYS", "3650")
CN_RE  = re.compile(r"^convoy-tls-([a-z0-9]+)$")   # CN must be convoy-tls-<node>


def ensure_ca():
    """Create the CA (ca.key + ca.crt) in the vault on first boot. Idempotent:
    if ca.crt already exists we keep it. This is the one secret the factory holds."""
    if os.path.exists(CA_CRT) and os.path.exists(CA_KEY):
        print("[factory] CA already present in vault", flush=True)
        return
    os.makedirs(VAULT, exist_ok=True)
    subprocess.run(
        ["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
         "-keyout", CA_KEY, "-out", CA_CRT, "-days", "3650",
         "-subj", "/CN=convoy-tls-ca"],
        check=True, capture_output=True)
    os.chmod(CA_KEY, 0o600)
    print("[factory] minted a fresh CA into the vault (ca.key never leaves here)", flush=True)


def _cn_of_csr(csr_path):
    out = subprocess.run(
        ["openssl", "req", "-in", csr_path, "-noout", "-subject"],
        capture_output=True, text=True, check=True).stdout
    m = re.search(r"CN\s*=\s*([^,/\n]+)", out)
    return m.group(1).strip() if m else None


def sign(csr_pem: bytes) -> bytes:
    with tempfile.TemporaryDirectory() as d:
        csr = os.path.join(d, "req.csr")
        crt = os.path.join(d, "out.crt")
        ext = os.path.join(d, "v.ext")
        srl = os.path.join(d, "ca.srl")
        with open(csr, "wb") as f:
            f.write(csr_pem)

        # Prove the requester holds the private key for this CSR (self-signature).
        subprocess.run(["openssl", "req", "-in", csr, "-noout", "-verify"],
                       check=True, capture_output=True)

        cn = _cn_of_csr(csr)
        m = CN_RE.match(cn or "")
        if not m:
            raise ValueError(f"refused CN: {cn!r}")
        node = m.group(1)

        # CA-CONTROLLED extensions. We deliberately DO NOT copy the CSR's own
        # requested extensions — the CA dictates identity, not the requester.
        with open(ext, "w") as f:
            f.write(f"subjectAltName=DNS:convoy-tls-{node},DNS:localhost,IP:127.0.0.1\n")
            f.write("extendedKeyUsage=serverAuth,clientAuth\n")

        # Serial lives in a throwaway tmp file -> the vault can stay read-only.
        subprocess.run(
            ["openssl", "x509", "-req", "-in", csr, "-CA", CA_CRT, "-CAkey", CA_KEY,
             "-CAserial", srl, "-CAcreateserial", "-days", DAYS, "-extfile", ext,
             "-out", crt],
            check=True, capture_output=True)
        with open(crt, "rb") as f:
            return f.read()


class H(BaseHTTPRequestHandler):
    def _send(self, code, body, ctype="application/x-pem-file"):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == "/healthz":
            return self._send(200, b"ok\n", "text/plain")
        if self.path == "/ca.crt":
            with open(CA_CRT, "rb") as f:
                return self._send(200, f.read())
        self._send(404, b"not found\n", "text/plain")

    def do_POST(self):
        if self.path != "/sign":
            return self._send(404, b"not found\n", "text/plain")
        n = int(self.headers.get("Content-Length", "0"))
        csr = self.rfile.read(n)
        try:
            cert = sign(csr)
            self._send(200, cert)
            print(f"[factory] signed a CSR ({n} bytes in)", flush=True)
        except Exception as e:
            detail = getattr(e, "stderr", b"") or b""
            if isinstance(detail, bytes):
                detail = detail.decode(errors="replace")
            print(f"[factory] refused CSR: {e} {detail}", flush=True)
            self._send(400, f"sign failed: {e}\n".encode(), "text/plain")

    def log_message(self, *a):
        pass


if __name__ == "__main__":
    ensure_ca()
    print(f"[factory] CA signing service listening on :{PORT} (vault={VAULT})", flush=True)
    ThreadingHTTPServer(("0.0.0.0", PORT), H).serve_forever()
