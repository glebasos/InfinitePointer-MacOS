#!/bin/bash
# Creates a self-signed code-signing identity in the login keychain.
#
# Why: an ad-hoc signature's designated requirement is a bare hash of the
# binary, so every rebuild looks like a different app to macOS and the
# Accessibility grant is lost. Signing with a stable certificate makes the
# designated requirement point at the certificate instead, so the grant
# survives rebuilds — you approve InfinitePointer once and never again.
#
# Safe to re-run: it does nothing if the identity already exists.

set -euo pipefail

CN="InfinitePointer Code Signing"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"

if security find-identity -v -p codesigning | grep -qF "$CN"; then
    echo "Identity already present:"
    security find-identity -v -p codesigning | grep -F "$CN"
    exit 0
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

cat > "$TMP/openssl.cnf" <<CNF
[ req ]
distinguished_name = dn
x509_extensions    = ext
prompt             = no

[ dn ]
CN = $CN

[ ext ]
basicConstraints       = critical,CA:false
keyUsage               = critical,digitalSignature
extendedKeyUsage       = critical,codeSigning
subjectKeyIdentifier   = hash
CNF

echo "==> generating self-signed code-signing certificate"
openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes \
    -config "$TMP/openssl.cnf" \
    -keyout "$TMP/key.pem" -out "$TMP/cert.pem" 2>/dev/null

echo "==> verifying extensions"
openssl x509 -in "$TMP/cert.pem" -noout -text | grep -A1 "Extended Key Usage"

echo "==> packaging as PKCS#12"
# A throwaway passphrase, not a blank one: macOS "security" rejects
# blank-password PKCS#12 bundles produced by LibreSSL with a MAC verification
# error. The bundle and this passphrase live only inside $TMP and are deleted
# on exit.
TRANSFER_PASS="$(openssl rand -hex 16)"
openssl pkcs12 -export -out "$TMP/id.p12" \
    -inkey "$TMP/key.pem" -in "$TMP/cert.pem" -passout "pass:$TRANSFER_PASS"

echo "==> importing into login keychain"
# -T grants codesign access to the private key without a prompt per use.
security import "$TMP/id.p12" -k "$KEYCHAIN" -P "$TRANSFER_PASS" \
    -T /usr/bin/codesign -T /usr/bin/security

echo "==> marking the certificate as trusted for code signing"
# Scoped deliberately: -p codeSign trusts it ONLY for signing code, not for TLS
# or anything else. macOS will ask for your password here, because changing
# certificate trust settings is a privileged operation.
security find-certificate -c "$CN" -p > "$TMP/cert.pem"
security add-trusted-cert -r trustRoot -p codeSign -k "$KEYCHAIN" "$TMP/cert.pem"

echo
echo "==> done. identities now available:"
security find-identity -v -p codesigning
echo
echo "Now build with:  make install SIGN_ID=\"$CN\""
