# bcrypt-PBKDF

`stdlib.crypto_bcrypt_pbkdf` implements OpenBSD `bcrypt_pbkdf`, the
passphrase KDF that encrypted `openssh-key-v1` files name as `bcrypt`. It
follows OpenBSD `lib/libutil/bcrypt_pbkdf.c` revision 1.17 and the Blowfish
key schedule of OpenSSH portable `openbsd-compat/blowfish.c`. Import it from
the source stdlib with `--stdlib-root`.

It is not PBKDF2 and not the `$2b$` bcrypt password hash, and the module has
no Blowfish cipher API and no SSH parsing.

## API

```lisp
(kdf.derive passphrase salt rounds length policy cancelled?) : kdf.BcryptPbkdfResult
```

- `passphrase` borrows a live `crypto_secret.SecretBytes`. It is neither
  consumed nor copied out of its owner.
- `salt` borrows public bytes, and `rounds` is the public round count from
  the key file.
- `length` is the number of derived bytes. OpenSSH `aes256-ctr` asks for
  48: 32 key bytes followed by 16 IV bytes.
- `policy` is a `BcryptPbkdfPolicy` that the caller supplies explicitly. It
  sets inclusive maxima for passphrase bytes, salt bytes, rounds, output bytes
  and work. Work counts bcrypt-hash units, `rounds * ceil(length / 32)`.
- `cancelled?` is a `(-> bool)` callback that is polled at unit boundaries.

The result is `BcryptPbkdfOk` with an opaque, move-only, cleanup-owned
`BcryptPbkdfKey` of exactly `length` bytes, or `BcryptPbkdfErr` with no key.
Close the key with `close-key` or `with`. `key-length` reports its length.
`key-copy-range!` copies a checked range into a distinct live `SecretBytes`,
for example the key and the IV. Crypto implementations can use the unsafe
`key-read-pointer`. The key cannot be constructed, cloned, formatted or read
through a field outside the module.

## Validation order

The following checks run before any allocation, SHA-512 or Blowfish work, and
before the first cancellation poll:

1. The passphrase owner is live (`BcryptPbkdfSecretError SecretClosed`).
2. The policy is valid (`BcryptPbkdfInvalidPolicy`). Every maximum must be
   nonnegative. The passphrase maximum is at most 65,536, the salt maximum at
   most 1 MiB (OpenSSH portable's ceiling), the rounds maximum at most
   2^32 - 1 and the output maximum at most 1,024.
3. The passphrase and salt are not empty and are within the policy.
4. The rounds are between 1 and 2^32 - 1 and within the policy.
5. The output is between 1 and 1,024 bytes and within the policy.
6. The work is within the policy. Work is at most (2^32 - 1) * 32, so no
   product overflows.

Errors carry only these public reasons and numbers. A hostile key file that
asks for 2^32 - 1 rounds receives `BcryptPbkdfWorkLimit` at once.

## Algorithm

`stride = ceil(L / 32)` and `amount = ceil(L / stride)`. For each block
number `n`, starting at 1:

1. The salt digest is `SHA512(salt || BE32(n))`.
2. The bcrypt hash of `SHA512(passphrase)` and the salt digest gives the
   first 32-byte block. Each later round hashes the previous block with
   SHA-512 to get the next salt digest, runs the bcrypt hash again and XORs
   the result into the accumulator.
3. Accumulator byte `i` goes to `i * stride + n - 1` while that index is
   below `L`. The blocks are interleaved, not concatenated.

One bcrypt hash does the following:

1. It loads the P array and S-boxes, the first 1,042 32-bit words of the
   hexadecimal fraction of pi.
2. It runs one salted expansion with the salt digest as data and the
   passphrase digest as key.
3. It runs 64 pairs of unsalted expansions, salt digest first.
4. It enciphers the eight big-endian words of
   `OxychromaticBlowfishSwatDynamite` 64 times and stores every word
   little-endian.

## Secret handling

The passphrase digest, the salt digests, the Blowfish P/S state, the cipher
words, the current block and the XOR accumulator all live in one 4,520-byte
`SecretBytes` workspace. `derive` closes it, and so wipes it, on success,
error and cancellation. A failed or cancelled derivation also closes the
partial output. SHA-512 contexts finish through `consume-finalize-into!`, which
wipes them. After the core returns, `crypto_stack_scrub.tree!` reclaims
retired frames on a best-effort basis. This module is not part of the
`stage2-crypto-stack-residue` mutant gate. Registers and caches are out of
scope.

Loop counts and branches depend only on public lengths, rounds and block
counters. The reference EksBlowfish F function indexes the evolving S-boxes
with bytes derived from the secret. That is an inherited cache side channel:
this is not a constant-time primitive, and the tests are regression evidence,
not a side-channel audit.

## Cancellation

`cancelled?` is polled at these points:

- before the passphrase is hashed;
- immediately before and after every bcrypt-hash unit;
- before the key is published.

It is never polled inside a unit. A `true` result returns
`BcryptPbkdfCancelled` with the number of completed units, and all state is
wiped. The latency is therefore at most one unit, about 2.5 ms at opt2 on the
machine below.

`derive-controlled` accepts a borrowed `crypto_operation_poll.Poll` at the
same checkpoints. A caller can use `poll.until` with its sticky cancellation
flag and absolute monotonic deadline. A missed deadline or clock failure
returns `BcryptPbkdfInterrupted` with the public stop reason and completed
units. Cancellation still returns `BcryptPbkdfCancelled`.

## Vectors

The tests in `stdlib/tests/crypto_bcrypt_pbkdf_inline.tl` check the following vectors:

- the OpenBSD-compatible vectors collected by RustCrypto `bcrypt-pbkdf`.
  These cover embedded NUL bytes, rounds 4, 8 and 42, output lengths 16, 32
  and 64, and the long passphrase;
- RustCrypto's four isolated bcrypt-hash vectors, which separate a broken
  EksBlowfish core or a swapped salt and passphrase from the SHA-512 and
  interleave steps;
- Zig's 100-byte `openssh kdf` vector;
- 1, 31, 32 and 33-byte outputs from pyca/bcrypt and the unmodified OpenBSD C
  source built against OpenSSL SHA-512. The C source also gave the SHA-512
  of 1,023 and 1,024-byte outputs;
- one real OpenSSH key. It comes from
  `ssh-keygen -t ed25519 -Z aes256-ctr -a 16 -N 'typelisp bcrypt fixture'`
  with OpenSSH_10.6p1. Its salt is `7d96d522de69af6d36926c6b928f118d` and its
  derived 48 bytes are
  `16cdf19e…e3572` (key) || `b55cfa77…82d2bd2` (IV). They were confirmed
  once by decrypting the private section with AES-256-CTR to matching check
  words.

The tests run no external program. `tests/integration/stdlib_bcrypt_pbkdf.tl`
repeats the OpenSSH, interleave and NUL vectors through the safe API at opt0,
opt1 and opt2.

## Local measurements

These were measured on Linux x86-64 at opt2 on an AMD Ryzen 9 9950X. Each
time is the mean of 20 calls on a shared host.

| Request | Units | Time per call | Retired user instructions |
| --- | ---: | ---: | ---: |
| rounds 1, 48 bytes | 2 | 5.2 ms | |
| rounds 16, 48 bytes (`ssh-keygen.1` default) | 32 | 79.5 ms | 910,016,379 |
| rounds 24, 48 bytes (current `sshkey.c` default) | 48 | 117.5 ms | |

The OpenBSD C reference at `gcc -O2` takes about 76 ms for the rounds-16
request. Each call allocates the output and the 4,520-byte workspace in the
active arena, and both are retained until the arena is reset.
