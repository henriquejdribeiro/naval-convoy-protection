#!/bin/sh
# ============================================================================
# NODE-SIDE key generation + CSR.  Runs INSIDE the node's OWN container, for
# ITS OWN identity only.  There is NO central operator and NO for-loop: each
# node runs this file for itself, exactly like LAYER2/poc1/node/sign_telemetry.py
# is run by the drone's own machine container.
#
#   * The private key is created in /tls (the node's OWN volume) and NEVER
#     leaves this container — not to the vault, not to devops, not anywhere.
#   * The only thing that leaves is the CSR (a PUBLIC request: the node's
#     public key + its claimed identity, self-signed to prove key possession).
#   * The devops factory signs that CSR and returns only the certificate
#     (that round-trip is the next file; see fetch-cert step).
#
# Identity: the container knows who it is. Set NODE_NAME in its environment
# (e.g. NODE_NAME=node1b), or it falls back to the container hostname.
# ============================================================================
set -eu

NODE="${NODE_NAME:-$(hostname)}"      # this node's identity — nobody tells it from outside
TLS="${TLS_DIR:-/tls}"                # the node's own volume, mounted here
KEY="$TLS/$NODE.key"
CSR="$TLS/$NODE.csr"

# 1. Generate the private key IN PLACE, once. Idempotent: if we already have a
#    key we keep it (re-enrolling must not rotate the node's identity key).
if [ ! -s "$KEY" ]; then
  umask 077
  openssl genrsa -out "$KEY" 2048
  echo "[node:$NODE] generated a fresh private key (stays in this container)" >&2
else
  echo "[node:$NODE] reusing existing private key" >&2
fi
chmod 600 "$KEY"

# 2. Build the CSR. We ASK for our SAN + mTLS usage via -addext; the factory is
#    free to honour, narrow, or override these when it signs (the CA decides the
#    final extensions — a node does not get to dictate its own certificate).
openssl req -new -key "$KEY" \
  -subj "/CN=convoy-tls-$NODE" \
  -addext "subjectAltName=DNS:convoy-tls-$NODE,DNS:localhost,IP:127.0.0.1" \
  -addext "extendedKeyUsage=serverAuth,clientAuth" \
  -out "$CSR"

echo "[node:$NODE] CSR ready at $CSR — hand it to the devops factory to be signed" >&2

# 3. Emit the CSR on stdout so a caller can pipe it to the factory signing step.
cat "$CSR"
