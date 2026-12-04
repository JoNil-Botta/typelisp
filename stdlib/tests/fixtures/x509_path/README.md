# Certification-path fixtures

`stdlib/tests/x509_path_api.tl` reads two pinned files with `include-str`.
Compiling and running the test calls no OpenSSL, network or other certificate
engine. Neither file contains private keys.

| File | SHA-256 |
|---|---|
| chains.in | 45277368db1067808f9dafb218846b6e1d5f36b0cb1a352735255ec97613d1a4 |
| limbo.in | e2636511d190cb21c45a784bc30734fc22caaf04f80d44cd198c692f96838b88 |

## Generated chains (`chains.in`)

Each line is `name lowercase-DER-hex`. The file was generated once, on
2026-12-03, with OpenSSL 3.6.5:

```sh
stdlib/tests/fixtures/x509_path/generate.sh target/exp/x509-path-fixtures
```

The script makes fresh keys, so a rerun produces different bytes. Update the
hash above when you regenerate. The seven trailing-dot certificates (`ncx_*`,
`ncxd_*`, `nc_dot`) were added on 2026-12-04 with the same OpenSSL by running
only their lines of the script against the original work directory, so every
earlier line is unchanged. CA certificates are valid 2026-01-01 to
2036-01-01 and leaves 2026-06-01 to 2028-06-01 (all 00:00:00Z). The test
validates at 2027-01-01T00:00:00Z and probes the leaf boundaries. The script
describes each family: RSA PKCS#1, P-256 and RSA-PSS baselines; CA=false,
pathLen, EKU, keyUsage, unknown critical extension, critical
certificatePolicies and requireExplicitPolicy cases; SHA-384 and Ed25519
signatures; DNS/IP/dirName name constraints, including names and bases with
a trailing root dot; a two-certificate cycle; a
six-deep chain; and five mutually issued "Fan CA" certificates for the
candidate budget.

Independent check: `openssl verify -x509_strict -purpose sslserver -attime`
(at 2027-01-01) over the PEM copies in the work directory agreed with every
expected result except these documented policy differences:

- `ku_leaf` (keyEncipherment only): OpenSSL accepts it; this module requires
  digitalSignature for a TLS 1.3 leaf.
- `sha384_leaf`, `ed_leaf`: OpenSSL accepts them; these algorithms are
  unsupported here and fail closed.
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

## x509-limbo subset (`limbo.in`)

Seventeen cases from [x509-limbo](https://github.com/C2SP/x509-limbo) at commit
b12423782a88abead01141fa6582254e3eb49e74. x509-limbo is licensed under the
Apache License 2.0; its certificates are reproduced unchanged. Four are
real-world chains (`online::fastly.com`, `docs.python.org`, `google.com`,
`apple.com`); the rest cover pathLen, cycles, the "chain of pain" alternative
path, a 100-certificate ambiguous search and RFC 5280 DNS/IP name
constraints. They were extracted with:

```sh
curl -o limbo.json https://raw.githubusercontent.com/C2SP/x509-limbo/b12423782a88abead01141fa6582254e3eb49e74/limbo.json
python3 -I stdlib/tests/fixtures/x509_path/extract-limbo.py limbo.json
```

Each `case` line keeps limbo's expected result; the test asserts the reason.
One case deliberately differs: `online::apple.com` succeeds in limbo, but
its intermediate is signed with ECDSA P-384/SHA-384, so this module reports
`unsupported-algorithm`.
