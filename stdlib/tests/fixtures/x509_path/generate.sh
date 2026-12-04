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

emit r_root r_root2 r_int r_leaf r_other e_root e_int e_leaf p_int p_leaf \
  noca_int noca_leaf sub_int sub_leaf client_leaf client_int client_int_leaf \
  ku_leaf crit_leaf cp_leaf pc_int pc_leaf sha384_leaf ed_int ed_leaf nc_int \
  nc_ok nc_dns nc_suffix nc_excl nc_wild nc_ip ncdir_int ncdir_leaf cyc_a cyc_b \
  cyc_leaf d1 d2 d3 d4 d5 d6 d_leaf fan1 fan2 fan3 fan4 fan5 fan_leaf \
  ncx_int ncx_dot ncx_wild ncx_ok ncxd_int ncxd_leaf nc_dot
mv chains.tmp "$out"
sha256sum "$out"
