# P-256 private scalars

Import `stdlib.crypto_p256_secret` to derive a generator share or the fixed-width affine x-coordinate for a peer. Call `private-scalar` with a live `crypto_secret.Secret32` fixed owner holding a big-endian scalar. The constructor consumes the owner on every result. It checks all 32 bytes before deciding whether the value is in the interval from 1 through the group order minus one. Transfer rotates the storage generation. A successful result owns one cleanup obligation.

```lisp
(import stdlib.crypto_p256_secret as curve)
(import stdlib.crypto_secret as secret)

(define (derive
  [input : secret.SecretTransferInput]
  [peer : (& bytes)]
  [destination : (&mut secret.SecretFixed)]) : curve.DeriveStatus
  (match (curve.private-scalar input.value)
    [(ScalarErr error) (curve.DeriveErr error)]
    [(ScalarOk key)
      (with ([live key curve.close-scalar])
        (curve.peer-x! (& live) peer destination))]))
```

Use `generator-share` on a borrowed scalar to obtain a public `P256PublicPoint`. Encode it with `crypto_p256.public-point-to-bytes`. The peer route accepts SEC1 bytes because the public module permits callers to construct its point struct directly. It runs `public-point-parse` first and checks the sink's generation and exact 32-byte capacity before secret multiplication. It commits all 32 bytes in big-endian order, preserving leading zeros. On failure it returns a typed error and preserves the previous sink contents.

The scalar has a private field and exports no byte accessor, clone, formatter, serializer, hash or scalar equality operation. As for `SecretNominal`, TypeLisp's built-in owner identity comparison can distinguish handles. Only the owner holds the scalar bytes. Callers must protect any original material they supplied to the fixed owner.

## Arithmetic and cleanup

The table-free ladder scans 256 bits from most to least significant. Each bit feeds a word mask for two exchanges around one complete addition and one doubling. RCB Algorithms 4 and 6 use homogeneous projective coordinates with identity (0, 1, 0). The formulas handle identity, equal points and inverses on the same schedule. Field values use eight 32-bit Montgomery limbs. [Complete addition formulas for prime order elliptic curves](https://joostrenes.nl/publications/complete.pdf)

Addition retains the ninth word. Subtraction adds back a masked modulus after an eight-word borrow chain. Multiplication performs eight coarsely integrated operand-scanning rounds. Each multiply-accumulate fits in 64 bits. Since the low modulus word is all ones, the low product word is the Montgomery cancellation factor. The reduced candidate is below twice the modulus. The final eight-word subtraction selects the candidate or its difference with the modulus using the high borrow. All indices and carry-chain lengths are public.

Affine recovery multiplies X and, for the generator, Y by the same inverse of Z. Exponentiation by the public constant p−2 uses 256 squarings and 128 multiplies. The final zero mask covers every Z limb. An infinity result for an accepted key and point indicates an invariant failure or fault. Both routes finish the full computation before that check and perform cleanup before returning `UnexpectedInfinity`.

The workspace holds both ladder points, formula output and temporaries, reduction scratch, inversion state and uncommitted output. Its cleanup volatile-wipes its full capacity. Scalar cleanup poisons the nominal owner before nested cleanup. The constructor and both derivation routes run their operation bodies in local lambdas and call `crypto_stack_scrub.tree!` after the result returns. This covers early errors and success through the same cleanup point. The active arena reclaims the allocation itself. The public parser is variable-time over peer bytes. The secret arithmetic uses public domain constants from that module.

## Regression evidence

The integration fixture runs both routes against all 25 NIST P-256 CDH vectors. It also checks boundary scalars, leading-zero x, projective rescaling, equal and inverse points, malformed peer encodings, stale and mis-sized sinks, scalar retirement and a post-construction zero-scalar fault. [NIST ECC CDH primitive test vectors](https://csrc.nist.gov/CSRC/media/Projects/Cryptographic-Algorithm-Validation-Program/documents/components/ecccdhtestvectors.zip)

The assembly cases compile twice at opt1 and opt2 for Linux and Windows x86-64. Memcheck tracks all 32 scalar bytes as undefined through the emitted constructor scan and both multiplication schedules. A branch or effective address using those bits fails the probe. Separate negative controls introduce each defect. The Linux probe calls the original Windows integer kernel instructions with their target calling convention. This supplements native vector execution in the integration corpus. These are regression checks. A full side-channel or fault audit remains outstanding. The volatile scrub evidence covers the tested stack intervals and allocations. Registers, caches, dumps, fatal exits and physical fault resistance lie outside it.

Measurements below use a Linux x86-64 Ryzen 9 9950X and compiler base `b9e038831`. Callgrind counts include validation where applicable, owner cleanup and stack scrub. At opt1, one generator share used 51,748,336 instructions and one peer derivation used 51,792,348. The P-256 secret module's named text symbols totaled 11,486 bytes at opt1 and 7,742 at opt2 in the measurement fixture. At opt2, 32 successive generator operations took 20 ms for the three scalar classes. The corresponding peer batches took 19–20 ms. Reproduce the timing sample with `typelisp run tests/fixtures/p256-secret/measure.tl --stdlib-root stdlib --opt-level 2`. The six lines report elapsed milliseconds for scalar one, a dense scalar and a high-bit sparse scalar.

Each route added 672 bytes to peak live arena allocation, including the 32-byte storage header. The emitted retired-frame depth below the scrub caller reached 3,056 bytes on Linux and 3,136 on Windows at opt1. The target-specific volatile windows span 5,888 and 6,528 bytes respectively. The scrub itself accounts for the stack peak. Including the two call return addresses and its helper frame, it uses 7,456 bytes on Linux and 8,256 bytes on Windows below the calling frame at opt1. The Linux sentinel probe checked retired slots on constructor, generator and peer success, invalid scalar and peer input, and both post-multiplication infinity errors. Each of the seven calls also ran independently with its scrub removed and shortened at both optimization levels. The Windows interval analysis checked emitted frames at both levels.
