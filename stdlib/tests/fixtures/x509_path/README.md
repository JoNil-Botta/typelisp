# Certification-path fixtures

`stdlib/tests/x509_path_api.tl` reads three pinned files with `include-str`.
Compiling and running the test calls no OpenSSL, network or other certificate
engine. No file contains private keys.

| File | SHA-256 |
|---|---|
| chains.in | 3b470eb8c5fb5cfb582e079f4ffc4f3c922b8425169f3a30d8ed8840441acf7a |
| github.in | 01f5e7904f10023b12b588daeaa421103dd578ac668cfb38fcca3ee4044f7be1 |
| limbo.in | e2636511d190cb21c45a784bc30734fc22caaf04f80d44cd198c692f96838b88 |

## Generated chains (`chains.in`)

Each line is `name lowercase-DER-hex`. The file was generated once, on
2026-12-03, with OpenSSL 3.6.5:

```sh
sh generate.sh target/exp/x509-path-fixtures
```

where `generate.sh` is saved from the [generator script](#generator-script)
below. The repository keeps only TypeLisp implementation code, so the script
is kept here as documentation and never runs in CI. It makes fresh keys, so a rerun produces different bytes. Update the
hash above when you regenerate. The seven trailing-dot certificates (`ncx_*`,
`ncxd_*`, `nc_dot`) were added on 2026-12-04 with the same OpenSSL by running
only their lines of the script against the original work directory, so every
earlier line is unchanged. The SHA-384, P-384 and P-521 certificates (`k*`,
`m_*`, `q*`, `w_*`, `y_leaf`, `z_leaf`), which have their own roots, were added
the same way on 2026-12-11 with OpenSSL 4.1.1. CA certificates are valid 2026-01-01 to
2036-01-01 and leaves 2026-06-01 to 2028-06-01 (all 00:00:00Z). The test
validates at 2027-01-01T00:00:00Z and probes the leaf boundaries. The script
describes each family: RSA PKCS#1, P-256 and RSA-PSS baselines; CA=false,
pathLen, EKU, keyUsage, unknown critical extension, critical
certificatePolicies and requireExplicitPolicy cases; SHA-384 under RSA, P-256
and P-384, with unsupported PSS parameters, SHA-512, P-521 and Ed25519 beside
them; DNS/IP/dirName name constraints, including names and bases with
a trailing root dot; a two-certificate cycle; a
six-deep chain; and five mutually issued "Fan CA" certificates for the
candidate budget.

The six `pss256_*` and `pss384_*` leaves added on 2026-12-12 use the
`q_leaf` template and serials 501–506. The two suffix letters describe the
message and MGF1 hash parameters in order (`a` absent, `n` NULL). The
original `p_leaf` and `q_leaf` cover `nn`. For each remaining combination,
OpenSSL 4.1.1 `asn1parse -genconf` encoded an RSASSA-PSS AlgorithmIdentifier
with explicit fields 0, 1 and 2, the same hash in both positions and a
digest-sized salt. Both signature identifiers were replaced, the enclosing
DER lengths recomputed and the new TBSCertificate signed with `openssl dgst`
using the `q_int` key, PSS padding, matching MGF1 digest and salt length.
All eight paths passed the strict OpenSSL check below.

Independent check: `openssl verify -x509_strict -purpose sslserver -attime`
(at 2027-01-01) over the PEM copies in the work directory agreed with every
expected result except these documented policy differences:

- `ku_leaf` (keyEncipherment only): OpenSSL accepts it; this module requires
  digitalSignature for a TLS 1.3 leaf.
- `ed_leaf`, `q512_leaf`, `k512_leaf`, `w_leaf`, `qsalt_leaf` (PSS salt 32 with
  SHA-384) and `qmgf_leaf` (MGF1-SHA-256 with SHA-384): OpenSSL accepts them;
  these algorithms are unsupported here and fail closed.
- `pc_leaf` (requireExplicitPolicy): OpenSSL accepts it without
  `-policy_check`; this module keeps no policy tree and fails closed.
- `nc_wild` (`*.example.test` under excluded `bad.example.test`): OpenSSL
  accepts it; this module treats a wildcard that could cover an excluded name
  as excluded.
- `ncx_dot`, `ncx_wild`, `ncxd_leaf` (excluded `bad.example.test` against
  `x.bad.example.test.` and `*.example.test.`, and excluded
  `bad.example.test.` against `x.bad.example.test`): OpenSSL accepts them;
  this module drops one final root dot from names and bases, as
  `x509.service-identity` does, so they are excluded.
- `nc_dot` (`www.example.test.` under permitted `example.test`): OpenSSL
  rejects it as a permitted-subtree violation; this module accepts it for the
  same reason.

## github.com chains (`github.in`)

The two chains https://github.com served on 2026-12-11, in the same `name hex`
format and in the order sent (`leaf`, `int`, `cross`):

```sh
openssl s_client -connect github.com:443 -servername github.com -showcerts
openssl s_client -connect github.com:443 -servername github.com -showcerts \
  -sigalgs RSA-PSS+SHA256:RSA+SHA256:RSA+SHA384
```

`github_ec_*` has a P-256 leaf and intermediate, the latter signed
ecdsa-with-SHA384 by the P-384 Sectigo root E46; `github_rsa_*` has an
intermediate signed sha384WithRSAEncryption by the Sectigo root R46. `cross` is
the server's copy of that root, signed by an older USERTrust root. `root` (E46,
R46) and `top` (USERTrust ECC, RSA) are the self-signed roots of the Mozilla
store, from `/etc/ssl/certs/ca-certificates.crt`. Both leaves are valid at the
test's instant, 2027-01-01T00:00:00Z.

## x509-limbo subset (`limbo.in`)

Seventeen cases from [x509-limbo](https://github.com/C2SP/x509-limbo) at commit
b12423782a88abead01141fa6582254e3eb49e74. x509-limbo is licensed under the
Apache License 2.0; its certificates are reproduced unchanged. Four are
real-world chains (`online::fastly.com`, `docs.python.org`, `google.com`,
`apple.com`); the rest cover pathLen, cycles, the "chain of pain" alternative
path, a 100-certificate ambiguous search and RFC 5280 DNS/IP name
constraints. They were extracted with the [extractor](#extractor-script) below:

```sh
curl -o limbo.json https://raw.githubusercontent.com/C2SP/x509-limbo/b12423782a88abead01141fa6582254e3eb49e74/limbo.json
python3 -I extract-limbo.py limbo.json
```

Each `case` line keeps limbo's expected result; the test asserts the reason.

## Generator script

```sh
#!/usr/bin/env bash
# Regenerate stdlib/tests/fixtures/x509_path/chains.in with OpenSSL 3.6.
#
#   stdlib/tests/fixtures/x509_path/generate.sh [work-dir]
#
# Run once, by hand; tests never invoke it. Keys are fresh on every run and are
# left in the work directory (default target/exp/x509-path-fixtures), never
# checked in. Every run therefore produces different bytes: update the pinned
# SHA-256 in README.md and the test's key-dependent expectations together.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
work="${1:-target/exp/x509-path-fixtures}"
mkdir -p "$work"
work="$(cd "$work" && pwd)"
out="$here/chains.in"
cd "$work"
rm -f ./*.pem ./*.der ./*.csr chains.tmp

ca_from=20260101000000Z
ca_to=20360101000000Z
leaf_from=20260601000000Z
leaf_to=20280601000000Z
serial=100

cat > ext.cnf <<'EOF'
[root]
basicConstraints = critical,CA:true
keyUsage = critical,keyCertSign,cRLSign
subjectKeyIdentifier = hash
[ca]
basicConstraints = critical,CA:true
keyUsage = critical,keyCertSign,cRLSign
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid:always
[ca0]
basicConstraints = critical,CA:true,pathlen:0
keyUsage = critical,keyCertSign,cRLSign
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid:always
[ca_noca]
basicConstraints = critical,CA:false
keyUsage = critical,keyCertSign,cRLSign
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid:always
[ca_nc]
basicConstraints = critical,CA:true
keyUsage = critical,keyCertSign,cRLSign
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid:always
nameConstraints = critical,permitted;DNS:example.test,permitted;IP:10.0.0.0/255.0.0.0,excluded;DNS:bad.example.test
[ca_ncx]
basicConstraints = critical,CA:true
keyUsage = critical,keyCertSign,cRLSign
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid:always
nameConstraints = critical,excluded;DNS:bad.example.test
[ca_ncxd]
basicConstraints = critical,CA:true
keyUsage = critical,keyCertSign,cRLSign
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid:always
nameConstraints = critical,excluded;DNS:bad.example.test.
[ca_ncdir]
basicConstraints = critical,CA:true
keyUsage = critical,keyCertSign,cRLSign
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid:always
nameConstraints = critical,permitted;dirName:ncdir
[ncdir]
O = Permitted Directory
[ca_pc]
basicConstraints = critical,CA:true
keyUsage = critical,keyCertSign,cRLSign
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid:always
policyConstraints = critical,requireExplicitPolicy:0
[ca_client]
basicConstraints = critical,CA:true
keyUsage = critical,keyCertSign,cRLSign
extendedKeyUsage = clientAuth
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid:always
[fan]
basicConstraints = critical,CA:true
keyUsage = critical,keyCertSign,cRLSign
subjectKeyIdentifier = none
authorityKeyIdentifier = none
[leaf]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = serverAuth
subjectKeyIdentifier = none
authorityKeyIdentifier = keyid:always
subjectAltName = DNS:www.example.test
[leaf_fan]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = serverAuth
subjectKeyIdentifier = none
authorityKeyIdentifier = none
subjectAltName = DNS:www.example.test
[leaf_client]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = clientAuth
authorityKeyIdentifier = keyid:always
subjectAltName = DNS:www.example.test
[leaf_ku]
basicConstraints = critical,CA:false
keyUsage = critical,keyEncipherment
extendedKeyUsage = serverAuth
authorityKeyIdentifier = keyid:always
subjectAltName = DNS:www.example.test
[leaf_crit]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = serverAuth
authorityKeyIdentifier = keyid:always
subjectAltName = DNS:www.example.test
1.2.3.4 = critical,DER:0500
[leaf_cp]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = serverAuth
authorityKeyIdentifier = keyid:always
subjectAltName = DNS:www.example.test
certificatePolicies = critical,2.23.140.1.2.1
[leaf_nc_ok]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = serverAuth
authorityKeyIdentifier = keyid:always
subjectAltName = DNS:www.Example.TEST,DNS:example.test,IP:10.1.2.3
[leaf_nc_dns]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = serverAuth
authorityKeyIdentifier = keyid:always
subjectAltName = DNS:www.example.test,DNS:www.other.test
[leaf_nc_suffix]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = serverAuth
authorityKeyIdentifier = keyid:always
subjectAltName = DNS:wwwexample.test
[leaf_nc_excl]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = serverAuth
authorityKeyIdentifier = keyid:always
subjectAltName = DNS:x.bad.example.test
[leaf_nc_wild]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = serverAuth
authorityKeyIdentifier = keyid:always
subjectAltName = DNS:*.example.test
[leaf_nc_ip]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = serverAuth
authorityKeyIdentifier = keyid:always
subjectAltName = DNS:www.example.test,IP:192.168.1.1
[leaf_nc_dot]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = serverAuth
authorityKeyIdentifier = keyid:always
subjectAltName = DNS:www.example.test.
[leaf_ncx_dot]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = serverAuth
authorityKeyIdentifier = keyid:always
subjectAltName = DNS:x.bad.example.test.
[leaf_ncx_wild]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = serverAuth
authorityKeyIdentifier = keyid:always
subjectAltName = DNS:*.example.test.
[leaf_ncx_ok]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = serverAuth
authorityKeyIdentifier = keyid:always
subjectAltName = DNS:www.example.test.
[leaf_ncxd]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = serverAuth
authorityKeyIdentifier = keyid:always
subjectAltName = DNS:x.bad.example.test
EOF

key() { # name type
  case "$2" in
    rsa) openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$1.key" 2>/dev/null ;;
    ec) openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$1.key" ;;
    ec384) openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-384 -out "$1.key" ;;
    ec521) openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-521 -out "$1.key" ;;
    ed) openssl genpkey -algorithm ED25519 -out "$1.key" ;;
  esac
}

# cert name key subject-cn section from to issuer-name|self [x509 options...]
cert() {
  local name=$1 k=$2 cn=$3 section=$4 from=$5 to=$6 issuer=$7
  shift 7
  serial=$((serial + 1))
  openssl req -new -key "$k.key" -subj "/O=TypeLisp path fixture/CN=$cn" -out "$name.csr"
  if [ "$issuer" = self ]; then
    openssl x509 -req -in "$name.csr" -key "$k.key" -set_serial "$serial" \
      -not_before "$from" -not_after "$to" -extfile ext.cnf -extensions "$section" \
      "$@" -out "$name.pem" 2>/dev/null
  else
    openssl x509 -req -in "$name.csr" -CA "$issuer.pem" -CAkey "$issuer.ckey" -set_serial "$serial" \
      -not_before "$from" -not_after "$to" -extfile ext.cnf -extensions "$section" \
      "$@" -out "$name.pem" 2>/dev/null
  fi
  cp "$k.key" "$name.ckey"
  openssl x509 -in "$name.pem" -outform DER -out "$name.der"
}

emit() { # name...
  local name
  for name in "$@"; do
    printf '%s %s\n' "$name" "$(od -An -v -tx1 "$name.der" | tr -d ' \n')" >> chains.tmp
  done
}

for k in r_root r_int r_other noca nc ncdir pc client sub \
  cyc_a cyc_b d1 d2 d3 d4 d5 d6 fan1 fan2 fan3 fan4 fan5 leaf; do
  key "$k" rsa
done
key e_root ec
key e_int ec
key e_leaf ec
key ed_int ed
key ncx ec
key ncxd ec
key x_leaf ec

# RSA PKCS#1 v1.5 SHA-256 baseline: root, intermediate (pathlen 0), leaf.
cert r_root r_root "Path Root RSA" root $ca_from $ca_to self -sha256
cert r_root2 r_root "Path Root RSA" root $ca_from $ca_to self -sha256
cert r_int r_int "Path Int RSA" ca0 $ca_from $ca_to r_root -sha256
cert r_leaf leaf "www.example.test" leaf $leaf_from $leaf_to r_int -sha256
# Same subject as r_int under another key: verification must reject it.
cert r_other r_other "Path Int RSA" ca0 $ca_from $ca_to r_root -sha256
# P-256 ECDSA SHA-256.
cert e_root e_root "Path Root P-256" root $ca_from $ca_to self -sha256
cert e_int e_int "Path Int P-256" ca $ca_from $ca_to e_root -sha256
cert e_leaf e_leaf "www.example.test" leaf $leaf_from $leaf_to e_int -sha256
# RSA-PSS SHA-256 (MGF1-SHA-256, salt 32) under the RSA root.
pss=(-sha256 -sigopt rsa_padding_mode:pss -sigopt rsa_pss_saltlen:32 -sigopt rsa_mgf1_md:sha256)
cert p_int r_int "Path Int PSS" ca $ca_from $ca_to r_root "${pss[@]}"
cert p_leaf leaf "www.example.test" leaf $leaf_from $leaf_to p_int "${pss[@]}"
# Policy failures, each under r_root or r_int.
cert noca_int noca "Path Int NoCA" ca_noca $ca_from $ca_to r_root -sha256
cert noca_leaf leaf "www.example.test" leaf $leaf_from $leaf_to noca_int -sha256
cert sub_int sub "Path Sub RSA" ca $ca_from $ca_to r_int -sha256
cert sub_leaf leaf "www.example.test" leaf $leaf_from $leaf_to sub_int -sha256
cert client_leaf leaf "www.example.test" leaf_client $leaf_from $leaf_to r_int -sha256
cert client_int client "Path Int Client" ca_client $ca_from $ca_to r_root -sha256
cert client_int_leaf leaf "www.example.test" leaf $leaf_from $leaf_to client_int -sha256
cert ku_leaf leaf "www.example.test" leaf_ku $leaf_from $leaf_to r_int -sha256
cert crit_leaf leaf "www.example.test" leaf_crit $leaf_from $leaf_to r_int -sha256
cert cp_leaf leaf "www.example.test" leaf_cp $leaf_from $leaf_to r_int -sha256
cert pc_int pc "Path Int Policy" ca_pc $ca_from $ca_to r_root -sha256
cert pc_leaf leaf "www.example.test" leaf $leaf_from $leaf_to pc_int -sha256
cert sha384_leaf leaf "www.example.test" leaf $leaf_from $leaf_to r_int -sha384
cert ed_int ed_int "Path Int Ed25519" ca $ca_from $ca_to r_root -sha256
cert ed_leaf leaf "www.example.test" leaf $leaf_from $leaf_to ed_int
# Name constraints.
cert nc_int nc "Path Int Constrained" ca_nc $ca_from $ca_to r_root -sha256
for v in ok dns suffix excl wild ip; do
  cert "nc_$v" leaf "www.example.test" "leaf_nc_$v" $leaf_from $leaf_to nc_int -sha256
done
cert ncdir_int ncdir "Path Int DirName" ca_ncdir $ca_from $ca_to r_root -sha256
cert ncdir_leaf leaf "www.example.test" leaf $leaf_from $leaf_to ncdir_int -sha256
# Cycle: A is issued by B and B by A; neither reaches an anchor.
cert cyc_a0 cyc_a "Cycle A" root $ca_from $ca_to self -sha256
cert cyc_b0 cyc_b "Cycle B" root $ca_from $ca_to self -sha256
cert cyc_a cyc_a "Cycle A" ca $ca_from $ca_to cyc_b0 -sha256
cert cyc_b cyc_b "Cycle B" ca $ca_from $ca_to cyc_a0 -sha256
cert cyc_leaf leaf "www.example.test" leaf $leaf_from $leaf_to cyc_a0 -sha256
# Six-deep chain under r_root, for the depth bound.
cert d1 d1 "Deep 1" ca $ca_from $ca_to r_root -sha256
for i in 2 3 4 5 6; do
  cert "d$i" "d$i" "Deep $i" ca $ca_from $ca_to "d$((i - 1))" -sha256
done
cert d_leaf leaf "www.example.test" leaf $leaf_from $leaf_to d6 -sha256
# Five "Fan CA" certificates, each issued by the next key and none by an
# anchor, without key identifiers: every ordering is a candidate path.
for i in 1 2 3 4 5; do
  cert "fan${i}_0" "fan$i" "Fan CA" fan $ca_from $ca_to self -sha256
done
for i in 1 2 3 4 5; do
  cert "fan$i" "fan$i" "Fan CA" fan $ca_from $ca_to "fan$((i % 5 + 1))_0" -sha256
done
cert fan_leaf leaf "www.example.test" leaf_fan $leaf_from $leaf_to fan1_0 -sha256
# Trailing root dots, compared as x509.service-identity compares them: P-256
# leaves under an excluded-only CA, a dotted excluded base, and a dotted name
# under nc_int's permitted subtree.
cert ncx_int ncx "Path Int Excluded P-256" ca_ncx $ca_from $ca_to e_root -sha256
for v in dot wild ok; do
  cert "ncx_$v" e_leaf "www.example.test" "leaf_ncx_$v" $leaf_from $leaf_to ncx_int -sha256
done
cert ncxd_int ncxd "Path Int Dotted Base" ca_ncxd $ca_from $ca_to e_root -sha256
cert ncxd_leaf e_leaf "www.example.test" leaf_ncxd $leaf_from $leaf_to ncxd_int -sha256
cert nc_dot leaf "www.example.test" leaf_nc_dot $leaf_from $leaf_to nc_int -sha256
# SHA-384 with P-384, P-256 and RSA issuers, then unsupported algorithms.
key k_root ec384
key k_int ec384
key m_int ec
key q_root rsa
key q_int rsa
key w_root ec521
cert k_root k_root "Path Root P-384" root $ca_from $ca_to self -sha384
cert k_int k_int "Path Int P-384" ca $ca_from $ca_to k_root -sha384
cert k_leaf x_leaf "www.example.test" leaf $leaf_from $leaf_to k_int -sha384
cert k256_leaf x_leaf "www.example.test" leaf $leaf_from $leaf_to k_int -sha256
cert m_int m_int "Path Int P-256 under P-384" ca $ca_from $ca_to k_root -sha384
cert m_leaf x_leaf "www.example.test" leaf $leaf_from $leaf_to m_int -sha384
cert q_root q_root "Path Root RSA SHA-384" root $ca_from $ca_to self -sha384
cert q_int q_int "Path Int RSA SHA-384" ca $ca_from $ca_to q_root -sha384
cert q_leaf x_leaf "www.example.test" leaf $leaf_from $leaf_to q_int -sha384 \
  -sigopt rsa_padding_mode:pss -sigopt rsa_pss_saltlen:48 -sigopt rsa_mgf1_md:sha384
cert qsalt_leaf x_leaf "www.example.test" leaf $leaf_from $leaf_to q_int -sha384 \
  -sigopt rsa_padding_mode:pss -sigopt rsa_pss_saltlen:32 -sigopt rsa_mgf1_md:sha384
cert qmgf_leaf x_leaf "www.example.test" leaf $leaf_from $leaf_to q_int -sha384 \
  -sigopt rsa_padding_mode:pss -sigopt rsa_pss_saltlen:48 -sigopt rsa_mgf1_md:sha256
cert q512_leaf x_leaf "www.example.test" leaf $leaf_from $leaf_to q_int -sha512
cert k512_leaf x_leaf "www.example.test" leaf $leaf_from $leaf_to k_int -sha512
cert w_root w_root "Path Root P-521" root $ca_from $ca_to self -sha384
cert w_leaf x_leaf "www.example.test" leaf $leaf_from $leaf_to w_root -sha384
# Same subjects as k_int and q_int under the other key type, with no key
# identifiers, so path building still offers k_int and q_int as issuers.
cert z_int q_int "Path Int P-384" fan $ca_from $ca_to q_root -sha384
cert z_leaf x_leaf "www.example.test" leaf_fan $leaf_from $leaf_to z_int -sha384
cert y_int k_int "Path Int RSA SHA-384" fan $ca_from $ca_to k_root -sha384
cert y_leaf x_leaf "www.example.test" leaf_fan $leaf_from $leaf_to y_int -sha384

emit r_root r_root2 r_int r_leaf r_other e_root e_int e_leaf p_int p_leaf \
  noca_int noca_leaf sub_int sub_leaf client_leaf client_int client_int_leaf \
  ku_leaf crit_leaf cp_leaf pc_int pc_leaf sha384_leaf ed_int ed_leaf nc_int \
  nc_ok nc_dns nc_suffix nc_excl nc_wild nc_ip ncdir_int ncdir_leaf cyc_a cyc_b \
  cyc_leaf d1 d2 d3 d4 d5 d6 d_leaf fan1 fan2 fan3 fan4 fan5 fan_leaf \
  ncx_int ncx_dot ncx_wild ncx_ok ncxd_int ncxd_leaf nc_dot \
  k_root k_int k_leaf k256_leaf m_int m_leaf q_root q_int q_leaf qsalt_leaf \
  qmgf_leaf q512_leaf k512_leaf w_root w_leaf z_leaf y_leaf
mv chains.tmp "$out"
sha256sum "$out"
```

## Extractor script

```python
"""Extract the pinned x509-limbo subset into limbo.in (run once, by hand).

    curl -o limbo.json https://raw.githubusercontent.com/C2SP/x509-limbo/<commit>/limbo.json
    python3 -I stdlib/tests/fixtures/x509_path/extract-limbo.py limbo.json

Tests never run this script. Each case becomes a `case` line (id, limbo's
expected result, validation time in epoch milliseconds) followed by `anchor`,
`inter` and `leaf` lines of lowercase DER hex. Cases without a limbo
validation time use 2026-12-01T00:00:00Z, inside the validity of limbo's
generated certificates (which begin in 1970) and after its expired ones.
"""
import base64
import datetime
import os
import sys

CASES = [
    "online::fastly.com",
    "online::docs.python.org",
    "online::google.com",
    "online::apple.com",
    "pathlen::intermediate-violates-pathlen-0",
    "pathlen::self-issued-certs-pathlen",
    "pathological::intermediate-cycle-distinct-cas",
    "pathological::multiple-chains-expired-intermediate",
    "pathological::pathological-chain-same-subject-distinct-key",
    "rfc5280::nc::permitted-dns-match",
    "rfc5280::nc::excluded-dns-match",
    "rfc5280::nc::permitted-ipv4-match",
    "rfc5280::nc::excluded-ipv6-match",
    "rfc5280::nc::permitted-self-issued",
    "rfc5280::nc::intermediate-with-san-rejected-by-root-nc",
    "rfc5280::nc::restrictive-permits-in-intermediates-widens",
    "rfc5280::nc::nc-forbids-dnsname-wildcard-san",
]


def der_hex(pem):
    body = "".join(line for line in pem.strip().splitlines() if not line.startswith("-----"))
    return base64.b64decode(body).hex()


def epoch_ms(stamp):
    return int(datetime.datetime.fromisoformat(stamp).timestamp() * 1000)


def main():
    import json
    with open(sys.argv[1]) as handle:
        cases = {case["id"]: case for case in json.load(handle)["testcases"]}
    out = []
    for name in CASES:
        case = cases[name]
        if case["validation_time"]:
            when = epoch_ms(case["validation_time"])
        else:
            when = epoch_ms("2026-12-01T00:00:00+00:00")
        out.append(f"case {name} {case['expected_result']} {when}")
        out += [f"anchor {der_hex(pem)}" for pem in case["trusted_certs"]]
        out += [f"inter {der_hex(pem)}" for pem in case["untrusted_intermediates"]]
        out.append(f"leaf {der_hex(case['peer_certificate'])}")
    target = os.path.join(os.path.dirname(os.path.abspath(__file__)), "limbo.in")
    with open(target, "w") as handle:
        handle.write("\n".join(out) + "\n")


main()
```
