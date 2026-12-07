#!/bin/sh
# Regenerate the disposable 2048-bit RSA fixtures (see README.md).
# Usage: sh gen-rsa2048.sh <scratch-dir>
# Needs ssh-keygen and openssl at authoring time only; tests never run them.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
work=${1:?usage: gen-rsa2048.sh <scratch-dir>}
mkdir -p "$work"
rm -f "$work/key" "$work/key.pub" "$work/clear" "$work/key.pem"
ssh-keygen -q -t rsa -b 2048 -a 4 -C c212-fixture -N fixture -f "$work/key"
cp "$work/key" "$here/rsa2048-encrypted.txt"
cp "$work/key" "$work/clear"
ssh-keygen -q -p -P fixture -N '' -f "$work/clear"
cp "$work/clear" "$here/rsa2048-clear.txt"
cut -d' ' -f2 "$work/key.pub" > "$here/rsa2048-public.txt"
# PKCS#1 PEM copy for the independent openssl signatures.
cp "$work/clear" "$work/key.pem"
ssh-keygen -q -p -N '' -m PEM -f "$work/key.pem"
# The signed message is the five bytes 2a 00 ff 00 0a used by the tests.
for bits in 256 512; do
  printf '\052\000\377\000\012' |
    openssl dgst "-sha$bits" -sign "$work/key.pem" |
    base64 -w0 > "$here/rsa2048-sha$bits.txt"
  printf '\n' >> "$here/rsa2048-sha$bits.txt"
done
