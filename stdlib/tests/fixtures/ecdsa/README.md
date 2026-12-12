# ECDSA fixtures

`cavp-sigver.in` holds NIST CAVP FIPS 186-4 ECDSA `SigVer.rsp`, the complete
`[P-256,SHA-384]`, `[P-384,SHA-256]` and `[P-384,SHA-384]` sections (45 cases:
9 pass, 36 fail), from
<https://csrc.nist.gov/CSRC/media/Projects/Cryptographic-Algorithm-Validation-Program/documents/dss/186-4ecdsatestvectors.zip>
(archive SHA-256
`fe47cc92b4cee418236125c9ffbcd9bb01c8c34e74a4ba195d954bcb72824752`). The
`[P-256,SHA-256]` section is in `stdlib/tests/crypto_ecdsa_api.tl`.

Each line is `curve hash result key message r s`: the curve and hash sizes, `P`
or `F`, then lowercase hex. `key` is `04 || Qx || Qy`; `Qx`, `Qy`, `r` and `s`
are padded to the field width. The test builds each DER signature from `r` and
`s` and reads nothing but this file.

The file's SHA-256 is
`e24f44ef04df5aa06ebd83878871e9e1e2bae43c0573ac817d50d01e39227b24`.
