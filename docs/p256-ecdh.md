# P-256 key generation and ECDH

Import `stdlib.crypto_p256_ecdh` from the source stdlib with
`--stdlib-root`. Call `generate` to obtain a fresh `KeyPair` and release
it with `close-key-pair` or scoped cleanup. The pair owns its private scalar
and exposes a borrowed SEC1 public share through `public-share`. The share
contains the byte `0x04` followed by the two 32-byte big-endian coordinates.

Each production generation uses the operating-system provider and permits up
to 128 complete 32-byte draws. A fixed-work range check accepts only
`1 <= d < n`. This samples the same distribution as drawing uniformly from
`0..n-2` and adding one. The candidate lives in fixed stack storage, is
wiped on every draw outcome, and uses no arena storage on rejection.
`RandomFailure` carries a provider error and `RejectionExhausted` carries
the number of completed draws. Tests can pass the `Injected` source to
`generate-from` under the `test` configuration, with a limit of 1 through
128. [NIST SP 800-56A Rev. 3, §5.6.1.2.2](https://csrc.nist.gov/pubs/sp/800/56/a/r3/final)

Call `agree!` with a borrowed pair, the full peer SEC1 encoding, and an
exclusive borrow of a live `crypto_secret.SecretFixed` created with `Secret32`. The core validates
the complete peer before reading the private scalar or allocating
multiplication scratch. A successful call writes all 32 bytes of the
big-endian shared x-coordinate, including any leading zero bytes. A failed
call preserves the pair and the sink's previous contents. The caller retains
the sink's cleanup obligation.

The API tests cover CAVP P-256 cases 0, 1, and 24. A separate two-party
fixture checks both public shares and both directions of an agreement with a
leading-zero result, independently reproduced with OpenSSL 3.6.5.
[NIST ECC CDH primitive test vectors](https://csrc.nist.gov/Projects/cryptographic-algorithm-validation-program/Component-Testing)

## Local measurements

Linux x86-64 at opt2 on an AMD Ryzen 9 9950X. The timing figures are the
median of three 64-operation runs.

| Operation | Entry and helper text bytes | Retired instructions | Maximum stack bytes touched | Added arena peak per operation | Time per operation |
| --- | ---: | ---: | ---: | ---: | ---: |
| OS key generation with first draw accepted | 1,462 | 17,987,354 | 6,672 | 840 B | 0.99 ms |
| ECDH agreement into an existing sink | 1,518 | 17,986,770 | 6,064 | 672 B | 1.28 ms |

The text column counts the entry and its directly generated lambdas in the
corresponding benchmark binary. The complete binaries contain 25,862 and
25,690 text bytes respectively, including runtime and curve arithmetic.
Callgrind counts userspace instructions through `generate-from` or
`peer-x!` after opt2 inlines the public forwarding calls. Lackey measures
stack accesses below each operation's entry stack pointer. Runtime allocation
counters measure added live arena bytes. The rejection-only test measures zero
allocated arena bytes across 128 draws.

The measurement fixture is `tests/fixtures/p256-ecdh/measure.tl`. Build it
with `--stdlib-root stdlib --no-prebuilt-stdlib --opt-level 2` for key
generation, add `--cfg agreement` for agreement, and add `--cfg single` to
profile one operation.
