## Crypto and remaining SSH results (#8197, crypto)

Mark 36 declarations at `d173ffac1`. Each is returned by an operation, and
dropping it loses a failure, a verification verdict or a progress decision.
Marker eligibility follows the returning API, not the spelling `Result`.

| Module | Count | Declarations | Rationale |
| --- | ---: | --- | --- |
| `stdlib/crypto_sha256` | 4 | `Sha256LengthResult`, `Sha256UpdateResult`, `Sha256FinalizeResult`, `Sha256FinalizeIntoResult` | Preserve length, update and finalize errors; a failed update leaves the state unchanged. |
| `stdlib/crypto_sha512` | 5 | `Sha512LengthResult`, `Sha512UpdateResult`, `Sha512FinalizeResult`, `Sha512FinalizeIntoResult`, `Sha384Result` | As SHA-256. |
| `stdlib/crypto_sha1_git` | 4 | `GitSha1LengthResult`, `GitSha1UpdateResult`, `GitSha1FinalizeResult`, `GitSha1FinalizeIntoResult` | As SHA-256. |
| `stdlib/crypto_rsa_core` | 3 | `ResultRsaPublicKey`, `ResultRsaPublicBytes`, `RsaPublicKeyInputValidation` | Preserve key parsing, exponentiation and input validation errors. `RsaPublicKeyInputValidation` is the result of the allocation-free input check. |
| `stdlib/crypto_rsa_verify` | 3 | `RsaVerifyResult`, `RsaMgf1Result`, `RsaDigestResult` | Preserve the verdict and hash or core failures. |
| `stdlib/crypto_prime_curve` | 2 | `ResidueResult`, `PublicPointResult` | Preserve parsing, inversion and point validation errors. |
| `stdlib/crypto_p256` | 1 | `ResultP256PublicPoint` | Preserve point validation errors. |
| `stdlib/crypto_ecdsa` | 3 | `EcdsaVerifyResult`, `PublicKeyResult`, `EcdsaOctetsResult` | Preserve the verdict, key validation and DER rejection. |
| `stdlib/crypto_p256_ecdh` | 1 | `CandidateResult` | Preserve the owned candidate and draw failures. |
| `stdlib/crypto_ed25519` | 4 | `Ed25519KeyResult`, `Ed25519VerifyResult`, `Ed25519SignResult`, `PointResult` | Preserve key rejection, the verdict, signing errors and fixed-base failures. |
| `stdlib/crypto_operation_poll` | 1 | `Status` | `Stop` is a required cancellation or deadline decision. |
| `stdlib/ssh_codec` | 1 | `Result` | Preserve malformed payloads and disconnect or unknown-number outcomes. |
| `stdlib/ssh_kex_exchange` | 1 | `Admission` | Preserve host-key reply rejection. |
| `stdlib/ssh_proposal` | 1 | `Selection` | `NoMatch` is a negotiation failure. |
| `stdlib/ssh_transport` | 2 | `Send`, `SessionString` | Preserve refusal and backpressure; both `SessionString` variants own the caller's buffer. |
| `stdlib/ssh_userauth_client` | 1 | `Signing` | Preserve the unreadable session owner. |
| `stdlib/ssh_credentials` | 2 | `EnumerationStart`, `SigningStart` | Preserve the skip or abort preflight failure. |

The lint found two discards, both of the 32-byte `R` and key prefix updates in
`crypto_ed25519/verify`. They now propagate to `Ed25519HashFailure` like the
signer's chained updates; a 64-byte prefix cannot exceed the SHA-512 length
limit, so no output changes.

Exclusions:

- Error payloads and kinds (`Sha256Error`, `Sha512Error`, `GitSha1Error`,
  `RsaCoreErrorKind`, `CurveErrorKind`, `Ed25519Rejection`, `StopReason` and the
  other `*Error` enums) are data.
- `LimbWidth`, `SecretSize`, `RsaSignAlgorithm` and the `crypto_operation_poll`
  `Poll` input are data or inputs. `HkdfSha256Block` is cleanup-owned state.
- `ssh_aes128_gcm/SshStatus` is per-direction accounting stored in
  `SshUsage`; the marked seal and open results carry it.
- `ssh_transport/Received` (`Packet` or `Empty`) reports presence, and
  `ssh_userauth_client/Converted` classifies a provider identity format.
- `ssh_known_hosts/Decision` is policy data inside the known_hosts report.
- Driver steps and transitions (`ssh_session/Step` and `Decision`,
  `ssh_transport/Outcome`, `ssh_userauth_client/Reply` and
  `ssh_client_transport/Step`) stay with the driver step audit above.

`tests/cli/crypto-must-use.cases` checks a discarded, a handled and an
acknowledged result from each SHA, RSA, ECDSA and Ed25519 verifier and the
poll status, unmarked error and data controls, and the `ssh_transport` and
`ssh_proposal` carriers, through source imports.
