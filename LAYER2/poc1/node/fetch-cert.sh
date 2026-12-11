#!/bin/sh
# ============================================================================
# NODE-SIDE cert enrollment, step 2 of 2. Runs INSIDE the node's OWN container,
# AFTER keygen.sh produced /tls/<node>.csr. The node ASKS the factory to sign
# its CSR, VERIFIES the result against the CA, and installs it. The private key
# never leaves this container — only the public CSR is sent out.
#
#   1. fetch the CA cert (trust anchor); if CA_SHA256 is pinned, enforce it
#   2. POST our CSR to the factory, receive our signed certificate
#   3. VERIFY the cert chains to the CA before trusting it (reject otherwise)
#   4. assemble the stunnel PEM (key + cert) and lock it down
#
# Needs: openssl + curl in the container. Env: NODE_NAME, FACTORY_URL, [CA_SHA256].
# ============================================================================
set -eu

NODE="${NODE_NAME:-$(hostname)}"
TLS="${TLS_DIR:-/tls}"
FACTORY="${FACTORY_URL:-http://convoy-certificate-authority:8888}"
KEY="$TLS/$NODE.key"; CSR="$TLS/$NODE.csr"; CRT="$TLS/$NODE.crt"
PEM="$TLS/$NODE.pem"; CA="$TLS/ca.crt"

[ -s "$CSR" ] || { echo "[node:$NODE] no CSR at $CSR — run keygen.sh first" >&2; exit 1; }

# 1. CA cert (public trust anchor). Pin it if a fingerprint was provided.
curl -fsS "$FACTORY/ca.crt" -o "$CA"
if [ -n "${CA_SHA256:-}" ]; then
  got="$(openssl x509 -in "$CA" -noout -fingerprint -sha256 | sed 's/.*=//; s/://g' | tr 'A-F' 'a-f')"
  want="$(printf '%s' "$CA_SHA256" | sed 's/://g' | tr 'A-F' 'a-f')"
  [ "$got" = "$want" ] || { echo "[node:$NODE] CA fingerprint MISMATCH (got $got) — refusing" >&2; exit 1; }
  echo "[node:$NODE] CA fingerprint pinned OK" >&2
else
  echo "[node:$NODE] NOTE: CA_SHA256 not set — trusting fetched CA (TOFU); pin it in production" >&2
fi

# 2. send our (public) CSR, receive our signed cert
curl -fsS -X POST --data-binary @"$CSR" "$FACTORY/sign" -o "$CRT"

# 3. the node verifies its OWN cert against the CA before using it
openssl verify -CAfile "$CA" "$CRT" >/dev/null \
  || { echo "[node:$NODE] issued cert does NOT verify against CA — refusing" >&2; exit 1; }

# 4. assemble the stunnel PEM (key + cert) and lock down
cat "$KEY" "$CRT" > "$PEM"
chmod 600 "$KEY" "$PEM"
echo "[node:$NODE] ENROLLED: $PEM verified + installed (private key never left this container)" >&2
