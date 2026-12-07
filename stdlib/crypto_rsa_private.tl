;# Two-prime RSA private-key import and the blinded CRT signing primitive.
;#
;# `import-crt-key` validates OpenSSH-order components (public `n,e` plus
;# cleanup-owned canonical `d,iqmp,p,q`) and builds an opaque, move-only,
;# poisonable `RsaCrtKey` that keeps only `p,q,dP,dQ,qInv` in the secret
;# kernel's padded storage. Every arithmetic step on a factor, a private
;# exponent or a blinding value goes through `stdlib.crypto_rsa_arith`; this
;# module never hands a secret to `crypto_rsa_core`'s public arithmetic.
;#
;# Import policy (TypeLisp policy modeled on FIPS 186-5 key generation, not an
;# RFC 8017 interoperability rule or a certification claim):
;# - n is 2048 to 8192 bits, odd, with an odd e in [3, 2^32-1], as checked by
;#   `crypto_rsa_core`; each factor fits the class factor width (class/2 bits).
;# - p and q are odd, distinct and at least 1024 bits. With h = floor(bits(n)/2)
;#   both lie in [2^(h-1), 2^(h+1)); given n = p*q this is exactly "the factor
;#   bit lengths differ by at most one". |p - q| > 2^(h-100).
;# - Either numeric order is accepted and nothing is swapped: `iqmp` is
;#   q^-1 mod p for the supplied p and q (RFC 8017 qInv).
;# - n = p*q exactly, 0 < d < n and 0 < iqmp < p.
;# - dP = d mod (p-1) and dQ = d mod (q-1) are nonzero with e*dP = 1 mod (p-1)
;#   and e*dQ = 1 mod (q-1). Together these are equivalent to
;#   e*d = 1 mod lcm(p-1, q-1) and imply gcd(e, lambda(n)) = 1, so no lcm or
;#   gcd is formed. q*iqmp = 1 mod p.
;# - Each factor passes strong Miller-Rabin with independent CSPRNG bases:
;#   64 rounds for factor classes up to 2048 bits, 128 above (OpenSSL's
;#   minimum schedule). Per factor the false-positive bound is 2^-128 resp.
;#   2^-256, so 2^-127 resp. 2^-255 for the key by the union bound.
;# - A base is 2 + (x mod (p-3)) for a draw x of W = 32*F + 8 bits (F factor
;#   limbs), accepted only below 2^W - (2^W mod (p-3)). Accepted bases are
;#   exactly uniform on [2, p-2]; each draw is accepted with probability above
;#   1 - 2^-8, and 32 draws per base cap the work. An RNG failure or the cap
;#   rejects the import without classifying a factor as prime.
;# Validation is a local import operation: its accept/reject decisions are
;# declassified step by step and its work may depend on the components. All
;# failures collapse to `RsaPrivateInvalidKey`, `RsaPrivateRandom` or
;# `RsaPrivateStorage` and carry no component value, width or stage.
;#
;# `sign-encoded-representative!` is the only private operation, an
;# `unsafe` contract boundary: the caller asserts that it passes an already
;# EMSA-encoded, exact modulus-width representative 0 <= m < n of its own
;# strict signature scheme; it is never raw RSA or decryption. The import
;# also caches the full-modulus Montgomery context (R^2, R, n0) so signing
;# never rebuilds it. It draws
;# xP then xQ of class/2 + 256 bits each (two fills, no retry), maps them to
;# rP = 2 + (xP mod (p-2)) and rQ = 2 + (xQ mod (q-2)), blinds m mod p by
;# rP^e, exponentiates by dP, unblinds with the Fermat inverse rP^(p-2) (the
;# same for q), recombines with qInv and releases s only after the kernel's
;# full-modulus check s^e mod n = m. A failed check or a CRT invariant fault
;# marks the key poisoned, wipes its private state and releases nothing.
;#
;# Blinding bound: reducing a uniform B-bit draw modulo L = p-2 < 2^C, with C
;# the factor class width and B = C + 256, is within r(L-r)/(L*2^B) <=
;# L/2^(B+2) < 2^-258 of uniform; two factors give < 2^-257. Excluding the
;# residue 1 from each factor's units adds 1/(p-1) + 1/(q-1) < 2^-1022 under
;# the 1024-bit factor floor, so the CRT-combined r is within 2^-256 of a
;# uniform unit modulo n. Every residue lies in [2, factor-1], so no gcd,
;# retry or variable-time inverse is needed.
;#
;# These are source and code-shape regression guards, not a complete
;# side-channel or microarchitectural proof.
;#
;# Usage: internal RSA signature schemes only.
(import stdlib.byte_buf as buf)
(import stdlib.crypto_random as random)
(import stdlib.crypto_rsa_arith as arith)
(import stdlib.crypto_rsa_core as core)
(import stdlib.crypto_secret as secret)
(import stdlib.crypto_stack_scrub as scrub)
(import stdlib.iterator)
(cfg test (import stdlib.test))

;: Bounded public failure categories. None carries component detail.
(defenum RsaPrivateError
  (RsaPrivateInvalidKey)
  (RsaPrivateRandom)
  (RsaPrivateStorage)
  (RsaPrivateUnusable)
  (RsaPrivateBadRepresentative)
  (RsaPrivateFault))

;: Validated CRT state before and after transfer into a key.
(defstruct CrtParts
  (:cleanup close-parts)
  (ws arith.Workspace (:owned) (:opaque))
  (p arith.SecretLimbs (:owned) (:opaque))
  (q arith.SecretLimbs (:owned) (:opaque))
  (dp arith.SecretLimbs (:owned) (:opaque))
  (dq arith.SecretLimbs (:owned) (:opaque))
  (q-inverse arith.SecretLimbs (:owned) (:opaque)))

;: A validated two-prime CRT signing key. Move-only; no getter exposes a
;: private component. After a detected fault it is poisoned: its private
;: state is wiped and every later signing attempt is refused.
(defstruct RsaCrtKey
  (:cleanup close-crt-key)
  (public core.RsaPublicKey (:opaque))
  (modulus arith.KeyModulus (:owned) (:opaque))
  (parts CrtParts (:owned) (:opaque))
  (p arith.PrimeFactor (:owned) (:opaque))
  (q arith.PrimeFactor (:owned) (:opaque))
  (live bool (:opaque)))

;: Owns the new key on success.
(defenum RsaCrtKeyResult
  (:cleanup close-crt-key-result)
  (:must-use)
  (OkRsaCrtKey RsaCrtKey (:owned))
  (ErrRsaCrtKey RsaPrivateError))

;: The exact modulus-width signature representative, or a failure.
(defenum RsaRepresentativeResult
  (:must-use)
  (OkRepresentative buf.ByteBuf)
  (ErrRepresentative RsaPrivateError))

;: Internal step completion.
(defenum Check
  (:must-use)
  (OkCheck)
  (ErrCheck RsaPrivateError))

;: A declassified or secret mask.
(defenum MaskCheck
  (:must-use)
  (OkMaskCheck u64)
  (ErrMaskCheck RsaPrivateError))

;: A new padded value.
(defenum LimbsCheck
  (:cleanup close-limbs-check)
  (:must-use)
  (OkLimbsCheck arith.SecretLimbs (:owned))
  (ErrLimbsCheck RsaPrivateError))

;: Allocated import state.
(defenum PartsCheck
  (:cleanup close-parts-check)
  (:must-use)
  (OkPartsCheck CrtParts (:owned))
  (ErrPartsCheck RsaPrivateError))

;: An admitted factor candidate.
(defenum CandidateCheck
  (:cleanup close-candidate-check)
  (:must-use)
  (OkCandidateCheck arith.CandidateModulus (:owned))
  (ErrCandidateCheck RsaPrivateError))

;: Released signature bytes.
(defenum ReleaseCheck
  (:must-use)
  (OkReleaseCheck buf.ByteBuf)
  (ErrReleaseCheck RsaPrivateError))

;: Every factor is at least this many bits.
(define factor-floor-bits : i64
  1024)

;: |p - q| must exceed 2^(floor(bits(n)/2) - separation-margin-bits).
(define separation-margin-bits : i64
  100)

;: Draws per Miller-Rabin base before the import is rejected.
(define base-attempt-limit : i64
  32)

;: Extra bits of every blinding draw beyond the factor class width.
(define blinding-extra-bits : i64
  256)

;: Largest draw: an 8192-bit class factor (4096 bits) plus 256 bits.
(define draw-capacity : i64
  544)

;: Rejection stage, recorded for tests only: p or q does not fit the factor width.
(define stage-width : i64
  1)

;: Rejection stage, recorded for tests only: a factor is not an odd value above two.
(define stage-odd : i64
  2)

;: Rejection stage, recorded for tests only: p equals q.
(define stage-distinct : i64
  3)

;: Rejection stage, recorded for tests only: a factor lies outside the balanced size window.
(define stage-balance : i64
  4)

;: Rejection stage, recorded for tests only: a factor is below the size floor.
(define stage-floor : i64
  5)

;: Rejection stage, recorded for tests only: |p - q| is not above the separation bound.
(define stage-separation : i64
  6)

;: Rejection stage, recorded for tests only: p * q does not equal n.
(define stage-modulus : i64
  7)

;: Rejection stage, recorded for tests only: d is zero, not below n, or too wide.
(define stage-d : i64
  8)

;: Rejection stage, recorded for tests only: iqmp is zero, not below p, or too wide.
(define stage-iqmp : i64
  9)

;: Rejection stage, recorded for tests only: dp is inconsistent with d and e for p.
(define stage-dp : i64
  10)

;: Rejection stage, recorded for tests only: dq is inconsistent with d and e for q.
(define stage-dq : i64
  11)

;: Rejection stage, recorded for tests only: q * iqmp is not one mod p.
(define stage-q-inverse : i64
  12)

;: Rejection stage, recorded for tests only: p failed Miller-Rabin.
(define stage-prime-p : i64
  13)

;: Rejection stage, recorded for tests only: q failed Miller-Rabin.
(define stage-prime-q : i64
  14)
(cfg
  test
  (define last-reject-stage : i64
    0))

;: Test entropy: 0 selects the OS; otherwise the xorshift64 state.
(cfg
  test
  (define test-rng : u64
    (cast 0 : u64)))

;: Test failure injection: the 1-based fill number that fails, or 0.
(cfg
  test
  (define test-fail-fill : i64
    0))
(cfg
  test
  (define fill-count : i64
    0))

;: Test fault injection: corrupt the p-domain CRT residue before recombining.
(cfg
  test
  (define crt-fault : bool
    false))

;: Test override of the Miller-Rabin round count, or 0 for the policy.
(cfg
  test
  (define test-prime-rounds : i64
    0))

;: Test hooks for signature schemes layered on this primitive: the
;: deterministic stream (0 selects the OS), the failing fill (0 = none,
;: counted from this call) and the CRT fault.
(cfg
  test
  (define (set-test-hooks! [rng : u64] [fail-fill : i64] [fault : bool]) : unit
    (set! test-rng rng)
    (set! fill-count 0)
    (set! test-fail-fill fail-fill)
    (set! crt-fault fault)))

;: Test hook: run `rounds` Miller-Rabin rounds per factor (0 restores the
;: policy) so inline tests can import 4096/8192-bit fixture keys whose
;: factors are known prime.
(cfg
  test
  (define (set-test-prime-rounds! [rounds : i64]) : unit
    (set! test-prime-rounds rounds)))

;: Map a kernel failure. Storage stays storage; a detected fault stays a
;: fault; every other kernel failure is an invalid key or invariant.
(define (from-arith [error : arith.RsaArithError]) : RsaPrivateError
  (match error
    [(ArithStorage _) (RsaPrivateStorage)]
    [(ArithFault) (RsaPrivateFault)]
    [_ (RsaPrivateInvalidKey)]))

;: Map a kernel status to a private-key check.
(define (checked [status : arith.ArithStatus]) : Check
  (match status
    [(OkArith) (OkCheck)]
    [(ErrArith error) (ErrCheck (from-arith error))]))

;: Map a kernel mask result to a private-key mask check.
(define (checked-mask [result : arith.MaskResult]) : MaskCheck
  (match result
    [(OkMask mask) (OkMaskCheck mask)]
    [(ErrMask error) (ErrMaskCheck (from-arith error))]))

;: Map a kernel limb result to a private-key limb check.
(define (fresh [result : arith.LimbsResult]) : LimbsCheck
  (match result
    [(OkLimbs value) (OkLimbsCheck value)]
    [(ErrLimbs error) (ErrLimbsCheck (from-arith error))]))

;: Constant-time equality mask of two secret limb values.
(define (equal [a : (& arith.SecretLimbs)] [b : (& arith.SecretLimbs)]) : MaskCheck
  (checked-mask (arith.limbs-equal-mask a b)))

;: Constant-time less-than mask of two secret limb values.
(define (less [a : (& arith.SecretLimbs)] [b : (& arith.SecretLimbs)]) : MaskCheck
  (checked-mask (arith.limbs-less-mask a b)))

;: Reject the import. The stage is visible to inline tests only.
(define (reject [_stage : i64]) : Check
  (cfg test (set! last-reject-stage _stage) unit)
  (ErrCheck (RsaPrivateInvalidKey)))

;: Declassify one import decision.
(define (expect [mask : u64] [stage : i64]) : Check
  (if (arith.set? mask)
    (OkCheck)
    (reject stage)))

;: A zero value of a public width.
(define (zero [class : arith.RsaArithClass] [width : arith.LimbWidth]) : LimbsCheck
  (fresh (arith.limbs-new class width)))

;: A public small value.
(define (small
  [class : arith.RsaArithClass]
  [width : arith.LimbWidth]
  [value : u64]) : LimbsCheck
  (match (fresh (arith.limbs-new class width))
    [(ErrLimbsCheck error) (ErrLimbsCheck error)]
    [(OkLimbsCheck out)
      (let
        [result out]
        (match (checked (arith.limbs-set-small! (&mut result) value))
          [(ErrCheck error)
            (arith.close-limbs result)
            (ErrLimbsCheck error)]
          [(OkCheck) (OkLimbsCheck result)]))]))

;: The public 2^bits at modulus width.
(define (power-of-two [class : arith.RsaArithClass] [bits : i64]) : LimbsCheck
  (let
    [raw : buf.ByteBuf (buf.with-capacity (+ (/ bits 8) 1))]
    (set! raw (buf.push raw (cast (shl 1 (% bits 8)) : u8)))
    (for [_ (iterator.range 0 (/ bits 8))]
      (set! raw (buf.push raw (cast 0 : u8))))
    (fresh
      (arith.limbs-from-public-be
        class
        (arith.ModulusWidth)
        (buf.as-bytes (& raw))))))

;: The public modulus at modulus width.
(define (modulus-of
  [class : arith.RsaArithClass]
  [public : (& core.RsaPublicKey)]) : LimbsCheck
  (let
    [raw : buf.ByteBuf (core.integer-to-bytes (& public.modulus))]
    (fresh
      (arith.limbs-from-public-be
        class
        (arith.ModulusWidth)
        (buf.as-bytes (& raw))))))

;: Load a secret component; a component too wide for its slot is invalid.
(define (load
  [class : arith.RsaArithClass]
  [width : arith.LimbWidth]
  [source : (& secret.SecretBytes)]
  [stage : i64]) : LimbsCheck
  (match (arith.limbs-from-secret-be class width source)
    [(OkLimbs value) (OkLimbsCheck value)]
    [(ErrLimbs (ArithWidthMismatch _ _))
      (match (reject stage)
        [(ErrCheck error) (ErrLimbsCheck error)]
        [(OkCheck) (ErrLimbsCheck (RsaPrivateInvalidKey))])]
    [(ErrLimbs error) (ErrLimbsCheck (from-arith error))]))

;: Fill one CSPRNG view. Inline tests count fills, inject failures and may
;: select a deterministic stream.
(define (fill! [out : (&mut bytes)]) : random.ResultFillRandom
  (cfg
    test
    (begin
      (set! fill-count (+ fill-count 1))
      (cond
        [(= fill-count test-fail-fill)
          (random.ErrFillRandom (random.CryptoRandomLinuxSystemError 5))]
        [(= test-rng (cast 0 : u64)) (random.fill-random! out)]
        [else (random.fill-random-with! out 256 test-step)]))
    (random.fill-random! out)))

;: Deterministic xorshift64 bytes for inline tests.
(cfg
  test
  (define (test-step [chunk : (&mut bytes)]) : random.CryptoRandomHostStep
    (let
      [count : i64 (buf.bytes-mut-length chunk)]
      (for [i (iterator.range 0 count)]
        (set! test-rng (bit-xor test-rng (shl test-rng 13)))
        (set! test-rng (bit-xor test-rng (shr test-rng 7)))
        (set! test-rng (bit-xor test-rng (shl test-rng 17)))
        (buf.bytes-set! chunk i (cast (bit-and test-rng 255) : u8)))
      (random.CryptoRandomHostFilled count))))

;: The staging buffer is aligned for an exact volatile wipe on every outcome.
(defstruct Draw
  (:repr c)
  (bytes (Array u8 544) (:align 8) (:opaque)))

;: One fresh draw of `count` bytes loaded as a secret value of `width`.
(define (draw
  [class : arith.RsaArithClass]
  [width : arith.LimbWidth]
  [count : i64]) : LimbsCheck
  (let
    [sample (Draw (make-array u8 544))]
    [result : LimbsCheck
      (match (fill! (__tl_bytes-mut-view sample.bytes 0 count))
        [(ErrFillRandom _) (ErrLimbsCheck (RsaPrivateRandom))]
        [(OkFillRandom)
          (match (secret.bytes-from-bytes
            (__tl_bytes-view sample.bytes 0 count)
            count)
            [(SecretBytesErr _) (ErrLimbsCheck (RsaPrivateStorage))]
            [(SecretBytesOk staged)
              (with
                ([owner staged secret.close-bytes])
                (fresh (arith.limbs-from-secret-be class width (& owner))))])])]
    (unsafe
      (secret.wipe-words!
        (ptr-cast (ptr-addr-of sample.bytes) : (MutPtr u64))
        (/ draw-capacity 8)))
    result))

;: Allocate the workspace, the loaded factors and coefficient, and zeroed
;: CRT exponents before any relation is checked.
(define (parts-new
  [class : arith.RsaArithClass]
  [p-source : (& secret.SecretBytes)]
  [q-source : (& secret.SecretBytes)]
  [iqmp-source : (& secret.SecretBytes)]) : PartsCheck
  (match (arith.workspace-new class)
    [(ErrWorkspace error) (ErrPartsCheck (from-arith error))]
    [(OkWorkspace ws)
      (match (load class (arith.FactorWidth) p-source stage-width)
        [(ErrLimbsCheck error)
          (arith.close-workspace ws)
          (ErrPartsCheck error)]
        [(OkLimbsCheck p)
          (match (load class (arith.FactorWidth) q-source stage-width)
            [(ErrLimbsCheck error)
              (arith.close-limbs p)
              (arith.close-workspace ws)
              (ErrPartsCheck error)]
            [(OkLimbsCheck q)
              (match (load class (arith.FactorWidth) iqmp-source stage-iqmp)
                [(ErrLimbsCheck error)
                  (arith.close-limbs q)
                  (arith.close-limbs p)
                  (arith.close-workspace ws)
                  (ErrPartsCheck error)]
                [(OkLimbsCheck q-inverse)
                  (match (zero class (arith.FactorWidth))
                    [(ErrLimbsCheck error)
                      (arith.close-limbs q-inverse)
                      (arith.close-limbs q)
                      (arith.close-limbs p)
                      (arith.close-workspace ws)
                      (ErrPartsCheck error)]
                    [(OkLimbsCheck dp)
                      (match (zero class (arith.FactorWidth))
                        [(ErrLimbsCheck error)
                          (arith.close-limbs dp)
                          (arith.close-limbs q-inverse)
                          (arith.close-limbs q)
                          (arith.close-limbs p)
                          (arith.close-workspace ws)
                          (ErrPartsCheck error)]
                        [(OkLimbsCheck dq)
                          (OkPartsCheck (CrtParts ws p q dp dq q-inverse))])])])])])]))

;: Admit an odd factor above two into a candidate context.
(define (candidate [ws : (&mut arith.Workspace)] [p : (& arith.SecretLimbs)]) : CandidateCheck
  (match (arith.candidate-new ws p)
    [(OkCandidate admitted) (OkCandidateCheck admitted)]
    [(ErrCandidate (ArithInvalidCandidate))
      (match (reject stage-odd)
        [(ErrCheck error) (ErrCandidateCheck error)]
        [(OkCheck) (ErrCandidateCheck (RsaPrivateInvalidKey))])]
    [(ErrCandidate error) (ErrCandidateCheck (from-arith error))]))

;: All ones when lower <= x < upper.
(define (within
  [x : (& arith.SecretLimbs)]
  [lower : (& arith.SecretLimbs)]
  [upper : (& arith.SecretLimbs)]) : MaskCheck
  (OkMaskCheck (bit-and (bit-not (try (less x lower))) (try (less x upper)))))

;: Distinctness, balance, factor floor and separation for a modulus of
;: `modulus-bits` bits. Values are only compared with public powers of two.
(define (factor-policy
  [class : arith.RsaArithClass]
  [p : (& arith.SecretLimbs)]
  [q : (& arith.SecretLimbs)]
  [modulus-bits : i64]) : Check
  (let
    [half : i64 (/ modulus-bits 2)]
    (with
      ([low (try (power-of-two class (- half 1))) arith.close-limbs]
        [high (try (power-of-two class (+ half 1))) arith.close-limbs]
        [floor
          (try (power-of-two class (- factor-floor-bits 1)))
          arith.close-limbs]
        [gap
          (try (power-of-two class (- half separation-margin-bits)))
          arith.close-limbs]
        [difference (try (zero class (arith.FactorWidth))) arith.close-limbs])
      (try (expect (bit-not (try (equal p q))) stage-distinct))
      (try
        (expect
          (bit-and
            (try (within p (& low) (& high)))
            (try (within q (& low) (& high))))
          stage-balance))
      (try
        (expect
          (bit-not (bit-or (try (less p (& floor))) (try (less q (& floor)))))
          stage-floor))
      (try (checked (arith.limbs-abs-diff! (&mut difference) p q)))
      (expect (try (less (& gap) (& difference))) stage-separation))))

;: dX = d mod (x-1), nonzero, with e*dX = 1 mod (x-1).
(define (crt-exponent
  [ws : (&mut arith.Workspace)]
  [class : arith.RsaArithClass]
  [d : (& arith.SecretLimbs)]
  [factor : (& arith.SecretLimbs)]
  [e : (& arith.SecretLimbs)]
  [out : (&mut arith.SecretLimbs)]
  [stage : i64]) : Check
  (with
    ([order (try (zero class (arith.FactorWidth))) arith.close-limbs]
      [product (try (zero class (arith.ModulusWidth))) arith.close-limbs]
      [residue (try (zero class (arith.FactorWidth))) arith.close-limbs]
      [one (try (small class (arith.FactorWidth) 1)) arith.close-limbs]
      [none (try (zero class (arith.FactorWidth))) arith.close-limbs])
    (try (checked (arith.limbs-sub-small! (&mut order) factor 1)))
    (try (checked (arith.limbs-reduce! ws out d (& order))))
    (try (checked (arith.limbs-mul! (&mut product) e out)))
    (try
      (checked (arith.limbs-reduce! ws (&mut residue) (& product) (& order))))
    (expect
      (bit-and
        (try (equal (& residue) (& one)))
        (bit-not (try (equal out (& none)))))
      stage)))

;: n = p*q, the RFC 8017 ranges of d and iqmp, dP/dQ and q*iqmp = 1 mod p.
(define (key-relations
  [class : arith.RsaArithClass]
  [public : (& core.RsaPublicKey)]
  [p-candidate : (& arith.CandidateModulus)]
  [parts : (&mut CrtParts)]
  [d-source : (& secret.SecretBytes)]) : Check
  (with
    ([n (try (modulus-of class public)) arith.close-limbs]
      [product (try (zero class (arith.ModulusWidth))) arith.close-limbs]
      [d
        (try (load class (arith.ModulusWidth) d-source stage-d))
        arith.close-limbs]
      [none (try (zero class (arith.ModulusWidth))) arith.close-limbs]
      [e
        (try (small class (arith.FactorWidth) (core.public-exponent public)))
        arith.close-limbs]
      [one (try (small class (arith.FactorWidth) 1)) arith.close-limbs]
      [q-mod-p (try (zero class (arith.FactorWidth))) arith.close-limbs]
      [unit-check (try (zero class (arith.FactorWidth))) arith.close-limbs])
    (try (checked (arith.limbs-mul! (&mut product) (& parts.p) (& parts.q))))
    (try (expect (try (equal (& product) (& n))) stage-modulus))
    (try
      (expect
        (bit-and
          (bit-not (try (equal (& d) (& none))))
          (try (less (& d) (& n))))
        stage-d))
    (try
      (expect
        (bit-and
          (bit-not (try (equal (& parts.q-inverse) (& none))))
          (try (less (& parts.q-inverse) (& parts.p))))
        stage-iqmp))
    (try
      (crt-exponent
        (&mut parts.ws)
        class
        (& d)
        (& parts.p)
        (& e)
        (&mut parts.dp)
        stage-dp))
    (try
      (crt-exponent
        (&mut parts.ws)
        class
        (& d)
        (& parts.q)
        (& e)
        (&mut parts.dq)
        stage-dq))
    (try
      (checked
        (arith.reduce!
          (&mut parts.ws)
          (arith.candidate-context p-candidate)
          (&mut q-mod-p)
          (& parts.q))))
    (try
      (checked
        (arith.mod-mul!
          (&mut parts.ws)
          (arith.candidate-context p-candidate)
          (&mut unit-check)
          (& q-mod-p)
          (& parts.q-inverse))))
    (expect (try (equal (& unit-check) (& one))) stage-q-inverse)))

;: Miller-Rabin rounds for a class: 64 up to 2048-bit factors, else 128.
(define (prime-rounds [class : arith.RsaArithClass]) : i64
  (cfg test (when (> test-prime-rounds 0) (return test-prime-rounds)) unit)
  (if (<= (/ (arith.class-bits class) 2) 2048)
    64
    128))

;: `rounds` strong Miller-Rabin rounds with bases uniform on [2, m-2].
(define (miller-rabin
  [ws : (&mut arith.Workspace)]
  [class : arith.RsaArithClass]
  [candidate : (& arith.CandidateModulus)]
  [m : (& arith.SecretLimbs)]
  [rounds : i64]
  [stage : i64]) : Check
  (let
    [draw-bits : i64 (+ (* 32 (arith.width-limbs class (arith.FactorWidth))) 8)]
    (with
      ([range (try (zero class (arith.FactorWidth))) arith.close-limbs]
        [span (try (power-of-two class draw-bits)) arith.close-limbs]
        [excess (try (zero class (arith.FactorWidth))) arith.close-limbs]
        [threshold (try (zero class (arith.ModulusWidth))) arith.close-limbs]
        [offset (try (zero class (arith.FactorWidth))) arith.close-limbs]
        [base (try (zero class (arith.FactorWidth))) arith.close-limbs])
      (try (checked (arith.limbs-sub-small! (&mut range) m 3)))
      (try (checked (arith.limbs-reduce! ws (&mut excess) (& span) (& range))))
      (try
        (checked (arith.limbs-abs-diff! (&mut threshold) (& span) (& excess))))
      (for [_ (iterator.range 0 rounds)]
        (let
          [accepted : bool false]
          [attempts : i64 0]
          (while (and (not accepted) (< attempts base-attempt-limit))
            (set! attempts (+ attempts 1))
            (with
              ([x
                  (try (draw class (arith.ModulusWidth) (/ draw-bits 8)))
                  arith.close-limbs])
              (when
                (arith.set? (try (less (& x) (& threshold))))
                (try
                  (checked
                    (arith.limbs-reduce! ws (&mut offset) (& x) (& range))))
                (try
                  (checked (arith.limbs-add-small! (&mut base) (& offset) 2)))
                (set! accepted true))))
          (unless accepted (return (ErrCheck (RsaPrivateRandom))))
          (match (arith.probable-prime-round ws candidate (& base))
            [(ErrProbe error) (return (ErrCheck (from-arith error)))]
            [(OkProbe passed) (unless passed (return (reject stage)))])))
      (OkCheck))))

;: Every import check after the factors were admitted as odd candidates.
(define (validate
  [class : arith.RsaArithClass]
  [public : (& core.RsaPublicKey)]
  [p-candidate : (& arith.CandidateModulus)]
  [q-candidate : (& arith.CandidateModulus)]
  [parts : (&mut CrtParts)]
  [d-source : (& secret.SecretBytes)]) : Check
  (try
    (factor-policy
      class
      (& parts.p)
      (& parts.q)
      (core.modulus-bit-length public)))
  (try (key-relations class public p-candidate parts d-source))
  (try
    (miller-rabin
      (&mut parts.ws)
      class
      p-candidate
      (& parts.p)
      (prime-rounds class)
      stage-prime-p))
  (miller-rabin
    (&mut parts.ws)
    class
    q-candidate
    (& parts.q)
    (prime-rounds class)
    stage-prime-q))

;: Import from borrowed sources; the caller owns and wipes them.
(define (import-key
  [public : core.RsaPublicKey]
  [d-source : (& secret.SecretBytes)]
  [iqmp-source : (& secret.SecretBytes)]
  [p-source : (& secret.SecretBytes)]
  [q-source : (& secret.SecretBytes)]) : RsaCrtKeyResult
  (let
    [class : arith.RsaArithClass
      (match (arith.class-of-key (& public))
        [(OkClass class) class]
        [(ErrClass _) (return (ErrRsaCrtKey (RsaPrivateInvalidKey)))])]
    (match (parts-new class p-source q-source iqmp-source)
      [(ErrPartsCheck error) (ErrRsaCrtKey error)]
      [(OkPartsCheck owned)
        (let
          [parts owned]
          (match (candidate (&mut parts.ws) (& parts.p))
            [(ErrCandidateCheck error)
              (close-parts parts)
              (ErrRsaCrtKey error)]
            [(OkCandidateCheck p-candidate)
              (match (candidate (&mut parts.ws) (& parts.q))
                [(ErrCandidateCheck error)
                  (arith.close-candidate p-candidate)
                  (close-parts parts)
                  (ErrRsaCrtKey error)]
                [(OkCandidateCheck q-candidate)
                  (match (validate
                    class
                    (& public)
                    (& p-candidate)
                    (& q-candidate)
                    (&mut parts)
                    d-source)
                    [(ErrCheck error)
                      (arith.close-candidate q-candidate)
                      (arith.close-candidate p-candidate)
                      (close-parts parts)
                      (ErrRsaCrtKey error)]
                    [(OkCheck)
                      (match (arith.key-modulus-new (&mut parts.ws) (& public))
                        [(ErrKeyModulus error)
                          (arith.close-candidate q-candidate)
                          (arith.close-candidate p-candidate)
                          (close-parts parts)
                          (ErrRsaCrtKey (from-arith error))]
                        [(OkKeyModulus modulus)
                          (OkRsaCrtKey
                            (RsaCrtKey
                              public
                              modulus
                              parts
                              (unsafe
                                (arith.promote-proven-prime p-candidate))
                              (unsafe
                                (arith.promote-proven-prime q-candidate))
                              true))])])])]))])))

;: Validate OpenSSH-order two-prime components and build a CRT key. Takes
;: ownership of `d`, `iqmp`, `p` and `q` and wipes them on every path; the
;: key keeps only padded p, q, dP, dQ and qInv. `public` must be the checked
;: outer public key the components were parsed with.
(define (import-crt-key
  [public : core.RsaPublicKey]
  [d : secret.SecretBytes]
  [iqmp : secret.SecretBytes]
  [p : secret.SecretBytes]
  [q : secret.SecretBytes]) : RsaCrtKeyResult
  (cfg test (set! last-reject-stage 0) unit)
  (let
    [result
      (with
        ([d-owner d secret.close-bytes]
          [iqmp-owner iqmp secret.close-bytes]
          [p-owner p secret.close-bytes]
          [q-owner q secret.close-bytes])
        (import-key public (& d-owner) (& iqmp-owner) (& p-owner) (& q-owner)))]
    (scrub.tree!)
    result))

;: The checked public key of a CRT key.
(define (crt-key-public [key : (& RsaCrtKey)]) : (& core.RsaPublicKey)
  (& key.public))

;: False once a detected fault has poisoned the key.
(define (crt-key-live? [key : (& RsaCrtKey)]) : bool
  key.live)

;: Mark the key poisoned, then wipe every private value in place.
(define (poison! [key : (&mut RsaCrtKey)]) : unit
  (set! key.live false)
  (arith.prime-retire! (&mut key.p))
  (arith.prime-retire! (&mut key.q))
  (arith.limbs-retire! (&mut key.parts.p))
  (arith.limbs-retire! (&mut key.parts.q))
  (arith.limbs-retire! (&mut key.parts.dp))
  (arith.limbs-retire! (&mut key.parts.dq))
  (arith.limbs-retire! (&mut key.parts.q-inverse)))

;: r = 2 + (x mod (factor - 2)), a uniform-enough residue in [2, factor-1].
(define (blinding-residue
  [ws : (&mut arith.Workspace)]
  [class : arith.RsaArithClass]
  [factor : (& arith.SecretLimbs)]
  [x : (& arith.SecretLimbs)]
  [out : (&mut arith.SecretLimbs)]) : Check
  (with
    ([order (try (zero class (arith.FactorWidth))) arith.close-limbs]
      [offset (try (zero class (arith.FactorWidth))) arith.close-limbs])
    (try (checked (arith.limbs-sub-small! (&mut order) factor 2)))
    (try (checked (arith.limbs-reduce! ws (&mut offset) x (& order))))
    (checked (arith.limbs-add-small! out (& offset) 2))))

;: out = ((m mod f) * r^e)^dX * r^-1 mod f = m^dX mod f in one factor domain.
(define (blinded-half
  [ws : (&mut arith.Workspace)]
  [class : arith.RsaArithClass]
  [prime : (& arith.PrimeFactor)]
  [exponent : (& arith.SecretLimbs)]
  [m : (& arith.SecretLimbs)]
  [r : (& arith.SecretLimbs)]
  [e : u64]
  [out : (&mut arith.SecretLimbs)]) : Check
  (with
    ([reduced (try (zero class (arith.FactorWidth))) arith.close-limbs]
      [mask (try (zero class (arith.FactorWidth))) arith.close-limbs]
      [blinded (try (zero class (arith.FactorWidth))) arith.close-limbs]
      [raised (try (zero class (arith.FactorWidth))) arith.close-limbs]
      [inverse (try (zero class (arith.FactorWidth))) arith.close-limbs])
    (try
      (checked (arith.reduce! ws (arith.prime-context prime) (&mut reduced) m)))
    (try
      (checked
        (arith.mod-exp-u32! ws (arith.prime-context prime) (&mut mask) r e)))
    (try
      (checked
        (arith.mod-mul!
          ws
          (arith.prime-context prime)
          (&mut blinded)
          (& reduced)
          (& mask))))
    (try
      (checked
        (arith.mod-exp!
          ws
          (arith.prime-context prime)
          (&mut raised)
          (& blinded)
          exponent)))
    (try (checked (arith.fermat-invert! ws prime (&mut inverse) r)))
    (checked
      (arith.mod-mul! ws (arith.prime-context prime) out (& raised) (& inverse)))))

;: Test hook: s1 := s1 - 1 mod p, a corrupted CRT intermediate.
(cfg
  test
  (define (inject-fault
    [ws : (&mut arith.Workspace)]
    [class : arith.RsaArithClass]
    [prime : (& arith.PrimeFactor)]
    [s1 : (&mut arith.SecretLimbs)]) : Check
    (if crt-fault
      (with
        ([one (try (small class (arith.FactorWidth) 1)) arith.close-limbs]
          [shifted (try (zero class (arith.FactorWidth))) arith.close-limbs])
        (try
          (checked
            (arith.mod-sub!
              ws
              (arith.prime-context prime)
              (&mut shifted)
              s1
              (& one))))
        (checked
          (arith.limbs-select!
            (bit-not (cast 0 : u64))
            s1
            (& shifted)
            (& shifted))))
      (OkCheck))))

;: Blinded CRT exponentiation of a range-checked representative.
(define (sign-core [key : (&mut RsaCrtKey)] [encoded : (& bytes)]) : ReleaseCheck
  (let
    [class : arith.RsaArithClass
      (match (arith.class-of-key (& key.public))
        [(OkClass class) class]
        [(ErrClass _) (return (ErrReleaseCheck (RsaPrivateUnusable)))])]
    [e : u64 (core.public-exponent (& key.public))]
    [draw-bytes : i64
      (+
        (* 4 (arith.width-limbs class (arith.FactorWidth)))
        (/ blinding-extra-bits 8))]
    (when
      (!= (buf.bytes-length encoded) (core.modulus-octet-width (& key.public)))
      (return (ErrReleaseCheck (RsaPrivateBadRepresentative))))
    (with
      ([m
          (try
            (fresh
              (arith.limbs-from-public-be class (arith.ModulusWidth) encoded)))
          arith.close-limbs]
        [n (try (modulus-of class (& key.public))) arith.close-limbs]
        [rp (try (zero class (arith.FactorWidth))) arith.close-limbs]
        [rq (try (zero class (arith.FactorWidth))) arith.close-limbs]
        [s1 (try (zero class (arith.FactorWidth))) arith.close-limbs]
        [s2 (try (zero class (arith.FactorWidth))) arith.close-limbs]
        [h (try (zero class (arith.FactorWidth))) arith.close-limbs]
        [s (try (zero class (arith.ModulusWidth))) arith.close-limbs])
      (unless
        (arith.set? (try (less (& m) (& n))))
        (return (ErrReleaseCheck (RsaPrivateBadRepresentative))))
      (with
        ([xp (try (draw class (arith.WideWidth) draw-bytes)) arith.close-limbs]
          [xq (try (draw class (arith.WideWidth) draw-bytes)) arith.close-limbs])
        (try
          (blinding-residue
            (&mut key.parts.ws)
            class
            (& key.parts.p)
            (& xp)
            (&mut rp)))
        (try
          (blinding-residue
            (&mut key.parts.ws)
            class
            (& key.parts.q)
            (& xq)
            (&mut rq))))
      (try
        (blinded-half
          (&mut key.parts.ws)
          class
          (& key.p)
          (& key.parts.dp)
          (& m)
          (& rp)
          e
          (&mut s1)))
      (try
        (blinded-half
          (&mut key.parts.ws)
          class
          (& key.q)
          (& key.parts.dq)
          (& m)
          (& rq)
          e
          (&mut s2)))
      (cfg
        test
        (try (inject-fault (&mut key.parts.ws) class (& key.p) (&mut s1)))
        unit)
      (try
        (checked
          (arith.crt-h!
            (&mut key.parts.ws)
            (& key.p)
            (&mut h)
            (& s1)
            (& s2)
            (& key.parts.q-inverse))))
      (try
        (checked
          (arith.crt-recombine!
            (&mut key.parts.ws)
            (& key.modulus)
            (&mut s)
            (& key.parts.q)
            (& h)
            (& s2))))
      (match (arith.release-verified
        (&mut key.parts.ws)
        (& key.modulus)
        (& s)
        (& m))
        [(OkRelease released) (OkReleaseCheck released)]
        [(ErrRelease error) (ErrReleaseCheck (from-arith error))]))))

;: Unsafe contract boundary, like `arith.promote-proven-prime`: this is
;: RSASP1, m^d mod n on whatever representative it is handed, so the caller
;: asserts that `encoded` is the complete output of a strict signature
;: encoding (EMSA-PKCS1-v1_5 here) of its own message, exactly the modulus
;: octet width and below n. It must never receive attacker-chosen or
;: ciphertext representatives: it is not raw RSA, decryption or a
;: chosen-padding operation. Blinding is fixed-work and internal. Only a
;: representative that passed s^e mod n = m is released. A fault poisons
;: the key (`RsaPrivateFault`); later calls return `RsaPrivateUnusable`.
;: Width/range and entropy failures leave the key live.
(unsafe
  (define (sign-encoded-representative!
    [key : (&mut RsaCrtKey)]
    [encoded : (& bytes)]) : RsaRepresentativeResult
    (unless key.live (return (ErrRepresentative (RsaPrivateUnusable))))
    (let
      [result : RsaRepresentativeResult
        (match (sign-core key encoded)
          [(OkReleaseCheck released) (OkRepresentative released)]
          [(ErrReleaseCheck error)
            (match error
              [(or (RsaPrivateInvalidKey) (RsaPrivateFault))
                (poison! key)
                (ErrRepresentative (RsaPrivateFault))]
              [_ (ErrRepresentative error)])])]
      (scrub.tree!)
      result)))

(cfg test (import stdlib.io))

;: Exact-width big-endian bytes of a minimal hex fixture.
(cfg
  test
  (define (padded [text : (& str)] [width : i64]) : buf.ByteBuf
    (let
      [raw : buf.ByteBuf (arith.hex-bytes text)]
      [out : buf.ByteBuf (buf.with-capacity width)]
      (for [_ (iterator.range 0 (- width (buf.length (& raw))))]
        (set! out (buf.push out (cast 0 : u8))))
      (for [i (iterator.range 0 (buf.length (& raw)))]
        (set! out (buf.push out (buf.ref (& raw) i))))
      out)))

(cfg
  test
  (define (secret-of [text : (& str)]) : secret.SecretBytes
    (let
      [raw : buf.ByteBuf (arith.hex-bytes text)]
      (match (secret.bytes-from-bytes
        (buf.as-bytes (& raw))
        (buf.length (& raw)))
        [(SecretBytesOk owned) owned]
        [(SecretBytesErr _) (io.panic "secret")]))))

(cfg
  test
  (define (public-of [n : (& str)]) : core.RsaPublicKey
    (let
      [n-bytes : buf.ByteBuf (arith.hex-bytes n)]
      [e-bytes : buf.ByteBuf (arith.hex-bytes "010001")]
      (match (core.parse-public-key
        (buf.as-bytes (& n-bytes))
        (buf.as-bytes (& e-bytes)))
        [(OkRsaPublicKey key) key]
        [(ErrRsaPublicKey _) (io.panic "public key")]))))

;: Import with the deterministic test stream.
(cfg
  test
  (define (import-of
    [n : (& str)]
    [d : (& str)]
    [iqmp : (& str)]
    [p : (& str)]
    [q : (& str)]) : RsaCrtKeyResult
    (set! test-rng (cast 7356 : u64))
    (import-crt-key
      (public-of n)
      (secret-of d)
      (secret-of iqmp)
      (secret-of p)
      (secret-of q))))

(cfg
  test
  (define (key-of
    [n : (& str)]
    [d : (& str)]
    [iqmp : (& str)]
    [p : (& str)]
    [q : (& str)]) : RsaCrtKey
    (match (import-of n d iqmp p q)
      [(OkRsaCrtKey key) key]
      [(ErrRsaCrtKey _) (io.panic "import")])))

(cfg
  test
  (define (error-code [error : RsaPrivateError]) : i64
    (match error
      [(RsaPrivateInvalidKey) 1]
      [(RsaPrivateRandom) 2]
      [(RsaPrivateStorage) 3]
      [(RsaPrivateUnusable) 4]
      [(RsaPrivateBadRepresentative) 5]
      [(RsaPrivateFault) 6])))

;: The rejection stage of an invalid key; its category is always invalid.
(cfg
  test
  (define (stage-of
    [n : (& str)]
    [d : (& str)]
    [iqmp : (& str)]
    [p : (& str)]
    [q : (& str)]) : i64
    (match (import-of n d iqmp p q)
      [(OkRsaCrtKey key)
        (close-crt-key key)
        (io.panic "accepted an invalid key")]
      [(ErrRsaCrtKey error)
        (test.assert-i64-eq (error-code error) 1 "invalid-key category")
        last-reject-stage])))

;: Sign an exact-width representative: 0 with the released bytes, else the
;: error code.
(cfg
  test
  (define (sign-code
    [key : (&mut RsaCrtKey)]
    [m : (& buf.ByteBuf)]
    [expected : (& buf.ByteBuf)]) : i64
    (match (unsafe
      (sign-encoded-representative! key (buf.as-bytes m)))
      [(OkRepresentative released)
        (test.assert-i64-eq
          (buf.length (& released))
          (buf.length expected)
          "released width")
        (for [i (iterator.range 0 (buf.length expected))]
          (test.assert-true
            (= (buf.ref (& released) i) (buf.ref expected i))
            "representative matches pow(m, d, n)"))
        0]
      [(ErrRepresentative error) (error-code error)])))

(cfg
  test
  (define (sign-hex [key : (&mut RsaCrtKey)] [m : (& str)] [s : (& str)]) : i64
    (let
      [width : i64 (core.modulus-octet-width (crt-key-public key))]
      [m-bytes : buf.ByteBuf (padded m width)]
      [s-bytes : buf.ByteBuf (padded s width)]
      (sign-code key (& m-bytes) (& s-bytes)))))

;: Import a valid key and match three pow(m, d, n) fixtures.
(cfg
  test
  (define (valid-key
    [n : (& str)]
    [d : (& str)]
    [iqmp : (& str)]
    [p : (& str)]
    [q : (& str)]
    [m0 : (& str)]
    [s0 : (& str)]
    [m1 : (& str)]
    [s1 : (& str)]
    [m2 : (& str)]
    [s2 : (& str)]) : unit
    (with
      ([key (key-of n d iqmp p q) close-crt-key])
      (test.assert-i64-eq (sign-hex (&mut key) m0 s0) 0 "m0")
      (test.assert-i64-eq (sign-hex (&mut key) m1 s1) 0 "m1")
      (test.assert-i64-eq (sign-hex (&mut key) m2 s2) 0 "m = n-1")
      (test.assert-true
        (arith.workspace-wiped? (& key.parts.ws))
        "workspace wiped")
      (test.assert-true (crt-key-live? (& key)) "still live"))))

(test
  crypto-rsa-private-2048-p-above-q
  (valid-key
    (& fx-a2048-n)
    (& fx-a2048-d)
    (& fx-a2048-iqmp)
    (& fx-a2048-p)
    (& fx-a2048-q)
    (& fx-a2048-m0)
    (& fx-a2048-s0)
    (& fx-a2048-m1)
    (& fx-a2048-s1)
    (& fx-a2048-m2)
    (& fx-a2048-s2)))

(test
  crypto-rsa-private-2048-p-below-q-phi-exponent
  (valid-key
    (& fx-b2048-n)
    (& fx-b2048-d)
    (& fx-b2048-iqmp)
    (& fx-b2048-p)
    (& fx-b2048-q)
    (& fx-b2048-m0)
    (& fx-b2048-s0)
    (& fx-b2048-m1)
    (& fx-b2048-s1)
    (& fx-b2048-m2)
    (& fx-b2048-s2)))

(test
  crypto-rsa-private-3072
  (valid-key
    (& fx-c3072-n)
    (& fx-c3072-d)
    (& fx-c3072-iqmp)
    (& fx-c3072-p)
    (& fx-c3072-q)
    (& fx-c3072-m0)
    (& fx-c3072-s0)
    (& fx-c3072-m1)
    (& fx-c3072-s1)
    (& fx-c3072-m2)
    (& fx-c3072-s2)))

(test
  crypto-rsa-private-2049-one-bit-imbalance
  (valid-key
    (& fx-d2049-n)
    (& fx-d2049-d)
    (& fx-d2049-iqmp)
    (& fx-d2049-p)
    (& fx-d2049-q)
    (& fx-d2049-m0)
    (& fx-d2049-s0)
    (& fx-d2049-m1)
    (& fx-d2049-s1)
    (& fx-d2049-m2)
    (& fx-d2049-s2)))

(cfg
  test
  (define (rejects-invalid-keys
    [n : (& str)]
    [d : (& str)]
    [iqmp : (& str)]
    [p : (& str)]
    [q : (& str)]) : unit
    (test.assert-i64-eq
      (stage-of (& fx-a2048-n-plus-2) d iqmp p q)
      stage-modulus
      "n mismatch")
    (test.assert-i64-eq
      (stage-of (& fx-dup-n) d iqmp (& fx-dup-p) (& fx-dup-p))
      stage-distinct
      "p == q")
    (test.assert-i64-eq
      (stage-of
        (& fx-composite-n)
        (& fx-composite-d)
        (& fx-composite-iqmp)
        (& fx-composite-p)
        (& fx-composite-q))
      stage-prime-p
      "composite p")
    (test.assert-i64-eq
      (stage-of
        (& fx-composite-n)
        (& fx-composite-d)
        (& fx-composite-iqmp)
        (& fx-composite-p)
        (& fx-composite-q))
      stage-prime-p
      "composite p with a fresh stream")
    (test.assert-i64-eq
      (stage-of n (& fx-a2048-d-plus-2) iqmp p q)
      stage-dp
      "wrong d")
    (test.assert-i64-eq (stage-of n n iqmp p q) stage-d "d = n")
    (test.assert-i64-eq
      (stage-of n d (& fx-a2048-iqmp-plus-1) p q)
      stage-q-inverse
      "wrong iqmp")
    (test.assert-i64-eq (stage-of n d p p q) stage-iqmp "iqmp = p")
    (test.assert-i64-eq
      (stage-of n d iqmp (& fx-a2048-p-plus-1) q)
      stage-odd
      "even factor")
    (test.assert-i64-eq
      (stage-of
        (& fx-wide-n)
        (& fx-wide-d)
        (& fx-wide-iqmp)
        (& fx-wide-p)
        (& fx-wide-q))
      stage-balance
      "two-bit factor imbalance")
    (test.assert-i64-eq
      (stage-of n d iqmp (& fx-wide-p) q)
      stage-width
      "factor wider than the class factor width")
    (test.assert-i64-eq
      (stage-of (& fx-sep-below-n) "03" "01" (& fx-sep-p) (& fx-sep-below-q))
      stage-separation
      "separation below 2^(h-100)")
    (test.assert-i64-eq
      (stage-of (& fx-sep-equal-n) "03" "01" (& fx-sep-p) (& fx-sep-equal-q))
      stage-separation
      "separation equal to 2^(h-100)")
    (test.assert-i64-eq
      (stage-of (& fx-sep-above-n) "03" "01" (& fx-sep-p) (& fx-sep-above-q))
      stage-dp
      "separation above 2^(h-100) passes the policy")
    (test.assert-i64-eq
      (stage-of (& fx-sep-above-n) "03" "01" (& fx-sep-above-q) (& fx-sep-p))
      stage-dp
      "separation is symmetric in the factor order")))

(test
  crypto-rsa-private-rejects-invalid-keys
  (rejects-invalid-keys
    (& fx-a2048-n)
    (& fx-a2048-d)
    (& fx-a2048-iqmp)
    (& fx-a2048-p)
    (& fx-a2048-q)))

(test
  crypto-rsa-private-factor-floor
  (let
    [class : arith.RsaArithClass (arith.class-of 2048)]
    (with
      ([p
          (arith.limbs-of class (arith.FactorWidth) (& fx-floor-p))
          arith.close-limbs]
        [q
          (arith.limbs-of class (arith.FactorWidth) (& fx-floor-q))
          arith.close-limbs])
      (set! last-reject-stage 0)
      (match (factor-policy class (& p) (& q) 2046)
        [(OkCheck) (test.assert-true false "1023-bit factors accepted")]
        [(ErrCheck error)
          (test.assert-i64-eq (error-code error) 1 "floor category")])
      (test.assert-i64-eq last-reject-stage stage-floor "factor floor")
      (match (factor-policy class (& p) (& q) 2044)
        [(OkCheck)
          (test.assert-true false "balanced 1023-bit factors accepted")]
        [(ErrCheck _)
          (test.assert-i64-eq
            last-reject-stage
            stage-floor
            "floor below balance")]))))

;: 3825123056546413051 = 149491 * 747451 * 34233211 is a strong pseudoprime
;: to every base 2..23; the drawn bases still find a witness.
(test
  crypto-rsa-private-miller-rabin-pseudoprime
  (let
    [class : arith.RsaArithClass (arith.class-of 2048)]
    [fixed : (Array u64 9) (array 2 3 5 7 11 13 17 19 23)]
    (with
      ([ws (arith.workspace-of class) arith.close-workspace]
        [value
          (arith.small-of class (arith.FactorWidth) 3825123056546413051)
          arith.close-limbs]
        [prime
          (arith.limbs-of class (arith.FactorWidth) (& fx-a2048-p))
          arith.close-limbs])
      (with
        ([candidate
            (arith.candidate-of (&mut ws) (& value))
            arith.close-candidate]
          [genuine
            (arith.candidate-of (&mut ws) (& prime))
            arith.close-candidate])
        (for [base (& fixed)]
          (with
            ([b
                (arith.small-of class (arith.FactorWidth) (deref base))
                arith.close-limbs])
            (match (arith.probable-prime-round (&mut ws) (& candidate) (& b))
              [(OkProbe passed) (test.assert-true passed "strong liar base")]
              [(ErrProbe _) (test.assert-true false "probe status")])))
        (set! test-rng (cast 7356 : u64))
        (set! last-reject-stage 0)
        (match (miller-rabin
          (&mut ws)
          class
          (& candidate)
          (& value)
          64
          stage-prime-p)
          [(OkCheck) (test.assert-true false "pseudoprime accepted")]
          [(ErrCheck error)
            (test.assert-i64-eq (error-code error) 1 "composite category")])
        (test.assert-i64-eq
          last-reject-stage
          stage-prime-p
          "pseudoprime rejected")
        (set! fill-count 0)
        (match (miller-rabin
          (&mut ws)
          class
          (& genuine)
          (& prime)
          64
          stage-prime-p)
          [(OkCheck) unit]
          [(ErrCheck _) (test.assert-true false "prime rejected")])
        (test.assert-true (>= fill-count 64) "one draw per round at least")
        (test.assert-true (< fill-count 70) "draws are rarely rejected")
        (set! fill-count 0)
        (set! test-fail-fill 1)
        (match (miller-rabin
          (&mut ws)
          class
          (& genuine)
          (& prime)
          64
          stage-prime-p)
          [(OkCheck) (test.assert-true false "RNG failure accepted")]
          [(ErrCheck error)
            (test.assert-i64-eq (error-code error) 2 "RNG failure category")])
        (set! test-fail-fill 0)
        (test.assert-i64-eq (prime-rounds class) 64 "1024-bit factors")
        (test.assert-i64-eq
          (prime-rounds (arith.class-of 4096))
          64
          "2048-bit factors")
        (test.assert-i64-eq
          (prime-rounds (arith.class-of 8192))
          128
          "4096-bit factors")))))

(test
  crypto-rsa-private-rng-failure-and-representative-range
  (set! fill-count 0)
  (set! test-fail-fill 1)
  (match (import-of
    (& fx-a2048-n)
    (& fx-a2048-d)
    (& fx-a2048-iqmp)
    (& fx-a2048-p)
    (& fx-a2048-q))
    [(OkRsaCrtKey key)
      (close-crt-key key)
      (test.assert-true false "import without entropy")]
    [(ErrRsaCrtKey error)
      (test.assert-i64-eq (error-code error) 2 "import RNG failure")])
  (set! test-fail-fill 0)
  (with
    ([key
        (key-of
          (& fx-a2048-n)
          (& fx-a2048-d)
          (& fx-a2048-iqmp)
          (& fx-a2048-p)
          (& fx-a2048-q))
        close-crt-key])
    (set! fill-count 0)
    (set! test-fail-fill 1)
    (test.assert-i64-eq
      (sign-hex (&mut key) (& fx-a2048-m0) (& fx-a2048-s0))
      2
      "xP fill failure")
    (test.assert-i64-eq fill-count 1 "one attempt")
    (set! fill-count 0)
    (set! test-fail-fill 2)
    (test.assert-i64-eq
      (sign-hex (&mut key) (& fx-a2048-m0) (& fx-a2048-s0))
      2
      "xQ fill failure")
    (test.assert-i64-eq fill-count 2 "two attempts")
    (set! test-fail-fill 0)
    (test.assert-true (crt-key-live? (& key)) "entropy failure keeps the key")
    (set! fill-count 0)
    (test.assert-i64-eq
      (sign-hex (&mut key) (& fx-a2048-m0) (& fx-a2048-s0))
      0
      "signs after entropy failures")
    (test.assert-i64-eq fill-count 2 "exactly two fills")
    (let
      [width : i64 (core.modulus-octet-width (crt-key-public (& key)))]
      [short : buf.ByteBuf (padded "01" (- width 1))]
      [at-n : buf.ByteBuf (padded (& fx-a2048-n) width)]
      [none : buf.ByteBuf (buf.with-capacity 0)]
      (set! fill-count 0)
      (test.assert-i64-eq
        (sign-code (&mut key) (& short) (& none))
        5
        "short width")
      (test.assert-i64-eq (sign-code (&mut key) (& at-n) (& none)) 5 "m = n")
      (test.assert-i64-eq fill-count 0 "no entropy for rejected input"))
    (test.assert-true (crt-key-live? (& key)) "range failure keeps the key")))

(test
  crypto-rsa-private-fault-poisons
  (with
    ([key
        (key-of
          (& fx-a2048-n)
          (& fx-a2048-d)
          (& fx-a2048-iqmp)
          (& fx-a2048-p)
          (& fx-a2048-q))
        close-crt-key])
    (set! crt-fault true)
    (test.assert-i64-eq
      (sign-hex (&mut key) (& fx-a2048-m0) (& fx-a2048-s0))
      6
      "corrupted s1 is caught by s^e mod n")
    (set! crt-fault false)
    (test.assert-false (crt-key-live? (& key)) "poisoned")
    (test.assert-true
      (arith.workspace-wiped? (& key.parts.ws))
      "workspace wiped")
    (for [value
      (array
        (& key.parts.p)
        (& key.parts.q)
        (& key.parts.dp)
        (& key.parts.dq)
        (& key.parts.q-inverse))]
      (match (arith.limbs-equal-mask value value)
        [(OkMask _) (test.assert-true false "private state still readable")]
        [(ErrMask _) unit]))
    (test.assert-i64-eq
      (sign-hex (&mut key) (& fx-a2048-m0) (& fx-a2048-s0))
      4
      "poisoned key refuses")
    (test.assert-i64-eq
      (sign-hex (&mut key) (& fx-a2048-m1) (& fx-a2048-s1))
      4
      "poisoned key refuses again")))

;: Montgomery products and fills of one signature.
(cfg
  test
  (define (sign-work [key : (&mut RsaCrtKey)] [m : (& str)] [s : (& str)]) : i64
    (let
      [before : i64 arith.mont-mul-count]
      (set! fill-count 0)
      (test.assert-i64-eq (sign-hex key m s) 0 "shape signature")
      (test.assert-i64-eq fill-count 2 "two fills")
      (- arith.mont-mul-count before))))

(test
  crypto-rsa-private-fixed-shape
  (with
    ([a
        (key-of
          (& fx-a2048-n)
          (& fx-a2048-d)
          (& fx-a2048-iqmp)
          (& fx-a2048-p)
          (& fx-a2048-q))
        close-crt-key]
      [b
        (key-of
          (& fx-b2048-n)
          (& fx-b2048-d)
          (& fx-b2048-iqmp)
          (& fx-b2048-p)
          (& fx-b2048-q))
        close-crt-key])
    (let
      [work : i64 (sign-work (&mut a) (& fx-a2048-m0) (& fx-a2048-s0))]
      (test.assert-true (> work 0) "counted")
      (test.assert-i64-eq
        (sign-work (&mut a) (& fx-a2048-m1) (& fx-a2048-s1))
        work
        "key a, m1")
      (test.assert-i64-eq
        (sign-work (&mut b) (& fx-b2048-m0) (& fx-b2048-s0))
        work
        "key b, m0")
      (test.assert-i64-eq
        (sign-work (&mut b) (& fx-b2048-m1) (& fx-b2048-s1))
        work
        "key b, m1"))))

(test
  crypto-rsa-private-wipes-sources
  (let
    [d : secret.SecretBytes (secret-of (& fx-a2048-d))]
    [p : secret.SecretBytes (secret-of (& fx-a2048-p))]
    [bad-q : secret.SecretBytes (secret-of (& fx-a2048-p))]
    [d-handle : secret.SecretHandle d.handle]
    [p-handle : secret.SecretHandle p.handle]
    (set! test-rng (cast 7356 : u64))
    (match (import-crt-key
      (public-of (& fx-a2048-n))
      d
      (secret-of (& fx-a2048-iqmp))
      p
      bad-q)
      [(OkRsaCrtKey key)
        (close-crt-key key)
        (test.assert-true false "p == q accepted")]
      [(ErrRsaCrtKey _) unit])
    (test.assert-false
      (unsafe
        (secret.storage-live? d-handle.storage d-handle.generation))
      "d closed")
    (test.assert-false
      (unsafe
        (secret.storage-live? p-handle.storage p-handle.generation))
      "p closed")
    (test.assert-true (arith.handle-zero? d-handle 256) "d wiped")
    (test.assert-true (arith.handle-zero? p-handle 128) "p wiped")))

(cfg
  test
  (define fx-a2048-n : String
    "d5bc900a75340e61947f9fc2df54e5ca56f0a6eb9313e81fccd85aeb713b943908b33171939ef3cbcfaf50c5769007dcc74998d1b37c6164fcd373aee3d5711e4952eba30373d13507cb7711082c6cc795fc8431ec69059ba13260df22ac4f94741609db921b1fd5d16de1576d52d204cb23d3f1dd2a65aad864d5aa14ea65f9087920bb378303b76532d3ba82d0e8440d2e21b34928aaa464f98c89dcf8288d6a81dc361af3f281304ddc6b0659a2048b32d1af8e47122f54d6914052cc5f14c8e07178e7bbea1a13d36fb6084176f5a86582ad202d1e85676357843563a89036be809ea0dc31b3598159585b84a927dedc920f6f4d51f3cb41725c168242c3"))
(cfg
  test
  (define fx-a2048-d : String
    "0430de6e08bb497908f235f33c8b145063fee2babb0aa6622b1bfc1ecd1ed2722c3ecc4f6cf903bf5c041d6007b08c2995f880d3e5aae4faed1c2cb4f2f2c417486fc73ab48b0eda752cc4fc0113a8523effbc1d4e59e4b09f8d3ae5c419a5d78cb5f694eb49fbbb95dc94110f499b79e1da36288348904d7050fc3d4558b7eb94cd39be62223efd87c7bea6a24512b81a062491715f1cf200a973c7e463684e443c712054d8d90177ec75e973609e75273022aa3731914bf7b1af825e5bdf04dcfa67756972f970f38b786e8cef1e171ba550b12e7c29ef410aca9513f06ed624e0542ddc684a71c0f6bcc206e7319bfcf23310e3852785426942ef1ca3c6e9"))
(cfg
  test
  (define fx-a2048-iqmp : String
    "7c765456e827bc2cc1858ab413ed95c17601b305bf1eeca21b1c155d81bad0492bd8998ad7a4cd0fcebfa5f2ca04b4bf823a5df6147b18b322812116f55e4965c983aebcfb65ec0e11a910c20236f1da4412d7fefb51b1e6404f99c3de1d78dc77036521487cc7908f9e38130a4e5677aedda481181391dc0a0afa7a4dcd7e7d"))
(cfg
  test
  (define fx-a2048-p : String
    "ea5175f18ac022e87f7a6e7ba5ec8d624a972ffad7542980eee9e605866fff6872722dfde451536b6b5930b86d6534bb6811f1503eb6eb3e5c4e801878f7b2ed948af5453a4f547acbb8aa99d3cdd736f5a2239eed28a12fa2df8a7c93ab84e7571b72ef1335aeccd88bed098a8208a2217d922d1ae56f3e8ececa6b5a49be89"))
(cfg
  test
  (define fx-a2048-q : String
    "e98390394b34a55ddc6db08f72d07d195a565c192ed7a2ab92382d069af318418aa659534e38527ba7fa2b2adf91e177beac23645376e666c193b50dbd6d85c38e8d6792b72b2831ab379685c3670fd6ca28eca5604540421f746fb90e6fb065c2f7ea53abb04a08fc8c3d2fddaed5848525e36cced5f388495a5b19e7bec3eb"))
(cfg
  test
  (define fx-a2048-m0 : String
    "9927d2033939332a1ba5ad375a41b7021d0c30af4da637878a11b86dbd849f0d7156ecdfd5ed297492211e23ade59ef320eb6b7b93525043369d30f68b31f38f3387c9b83767b494133a5dd6e879239d1e7322cf09ea9c0f1a6515b829f24397db71e9d997981d920692edbe8ac55ed5d5a3906285a8d4a2f0602dcf193055e7ce940933f625de1a7e6b7c39bd225f970ee8d2afce2a477204550dc4860aba49a9475f263d7bea9287df4040a7466f8c7a833e999dfdee1af68247c62a7e1f45986944d8ee8df3e4fff1a97828396f5fa5f90fede5c79d4cd92d1a581ba416ad0d87c445400ad9b82248aff437fbf4194b7eb60739adc0d0d68571935ab5fc03"))
(cfg
  test
  (define fx-a2048-s0 : String
    "a166c1b98c8e85af9acafbb58aa818839042513c9eca3c86ba1b5f963105ff9c0a2c9684be2b508aea3ca361b7b0fa9e189788ef568470854cdc6c10f30a87b72cd44bf329e903af22b4910349ad7c86a91140670dfa518aaf5a9c59640326956d47f82b1eeeb175aaa4c61d1adaeb05f077ea8e3f9cfd02f059d76d710962bc975cc66a67dd13b04ecb6a49f95000fedadbfbc89f2c9deb9d6500bdc8e2291e18d255c797dfc716d935e863617cf919a1816fd8f48452e664a5d27fcc000bc0c5e93bd759b4ec2538b4e6db7eca7c674ed0916987a0d6e1fbb5d8abdcb7478d654f3f9c5de5ae2ccb4bafe9e564dacb71fd92a9abef6766193972c939c8634a"))
(cfg
  test
  (define fx-a2048-m1 : String
    "c39aa6e0a657c493087e0e4c2ff46dc39178ff4d58a8315dce9e1aca7dfe8e81668ec3e11c9135756ad42d48586f706b97b8b0117f11a38f5ad6768cabeda326ab776c59d883cbcdb0d2973bf1dcbe21456e29f5defaa2f60c97d4a950881ef33353d8dacfcadfb699949dd6df61c03c216383bd4bb8000f3acd1be7edacc64efc357e758d7a5ca100b1e8484a8534f134bd380825890dafc8ff4df5db6a443eb593dd1c9e25a2be1c89669083c571ccd2cfead8bfa12f207f402c86ce3c1c6332977abbf6b9ef99748fee474a92a3cb5f094385c2d6879f14fbb74cbfc3dca0d5dfa8c3dda5fefff644e5b54169ebf704767d9fdd80addf29c567f8179c3d3d"))
(cfg
  test
  (define fx-a2048-s1 : String
    "38a7adb59fc001ffa7440beca4a5676c8afe023e6740e7e1cd7264ca96deb782b8252022bf89b85f05262418050396c98eecaf56e16913f2cd6372257d826927a1e51f236a89e8ffbbef31a63cfabee9abf460a86f8e9b5b4024813b3ff9a19dbdd72a5cde1b71ae769a724e959cfd766765019046b6dbe20bacda958fd810e509f18ad557af0de5bee683253c8733606838c47580b89c8623624c2b7b8766a04d1355165ee3bcd80d8e2f99e47dc5ad8d67c13a501bb7d2317453166aa597baf8c9694359687fa109b728e02e0007c32df6b96911ed131613497d17c4be8e41218ca9b380663b133ccc02d747f3854bc8fe8126ca97093bc426322f165b6cc7"))
(cfg
  test
  (define fx-a2048-m2 : String
    "d5bc900a75340e61947f9fc2df54e5ca56f0a6eb9313e81fccd85aeb713b943908b33171939ef3cbcfaf50c5769007dcc74998d1b37c6164fcd373aee3d5711e4952eba30373d13507cb7711082c6cc795fc8431ec69059ba13260df22ac4f94741609db921b1fd5d16de1576d52d204cb23d3f1dd2a65aad864d5aa14ea65f9087920bb378303b76532d3ba82d0e8440d2e21b34928aaa464f98c89dcf8288d6a81dc361af3f281304ddc6b0659a2048b32d1af8e47122f54d6914052cc5f14c8e07178e7bbea1a13d36fb6084176f5a86582ad202d1e85676357843563a89036be809ea0dc31b3598159585b84a927dedc920f6f4d51f3cb41725c168242c2"))
(cfg
  test
  (define fx-a2048-s2 : String
    "d5bc900a75340e61947f9fc2df54e5ca56f0a6eb9313e81fccd85aeb713b943908b33171939ef3cbcfaf50c5769007dcc74998d1b37c6164fcd373aee3d5711e4952eba30373d13507cb7711082c6cc795fc8431ec69059ba13260df22ac4f94741609db921b1fd5d16de1576d52d204cb23d3f1dd2a65aad864d5aa14ea65f9087920bb378303b76532d3ba82d0e8440d2e21b34928aaa464f98c89dcf8288d6a81dc361af3f281304ddc6b0659a2048b32d1af8e47122f54d6914052cc5f14c8e07178e7bbea1a13d36fb6084176f5a86582ad202d1e85676357843563a89036be809ea0dc31b3598159585b84a927dedc920f6f4d51f3cb41725c168242c2"))
(cfg
  test
  (define fx-b2048-n : String
    "b2ba18b57d8ad3803bcdce4499ac348635b2d4fd94e7274edd09d950627fc61555e6ede6e7365b5867ddd6a8772af12e2d2ce896a3346131a303e70738e92bc3e3a0377ed2b66d52ecce98420ac20e048c34123ee15edfe1aa857cdd253009cd158b9b6c07c1e109244347a3783a8e1de7767ade79d77be4b5fbd8225a0f8a87ad09e2eb44b8f23b08daee67bd361f2ddcc0c07a4d121ed0f01bf9bb5b019efcdacf4e6aa973ed966f55a0651f0e4d0d71e1a3960a0100bd558c6fb9677eac97fb830bb0f18bcf5b6257b485bbfdb8afc55229656b99b1108a1f2b52c4e8b3fe6c0cbfb6d4f78178f8e8ab36fadfe049b7c0b1df7cd4a640bb4bd68a465f6071"))
(cfg
  test
  (define fx-b2048-d : String
    "60d3832967ff3b0020e629966eaea5b2040b836a722e1cd493d98f1b0691f48d8081606794e194f13b2c2aec0fcb7ae82a5f470ebd1256899ea831946f179bb73f6d80433c02cb0d7eef99fb457ac63f5e79a35cdf9a17ae59448256089c92e2c18665c84c179443f09a6688404d70caf0a7f67eeb017bc477771e2bd620cf4a33f650a385f1134e3cfc4d02fa8732870cdd77b969f9c3791095b65b8d9fab00f31280e7ba7591165e819f7fdbb11e37719e00848f2618d6a118a6ef9c2c47f079bd903467bed00f840df570173cc5bcf25b87e4775ae68c06631f1e873c6a33789ff096650d28a0c976c47f1d58dd2e86cd0a7417378e7bcdaddbea3863c371"))
(cfg
  test
  (define fx-b2048-iqmp : String
    "1563cd441a98419dc7148b36bab94e8253188fb838fdca30ddc3ce8aa9f695c8b835645a328900df5b5060cf42700beb12cf7739e1304bd6e2759b5f6461fa1031d30584bf51ccab8e1bfa39465b58778a47534ef9f6e1f2fcd276444e3dd858a0d1df2181cff3a19a5bd4298344d2d773e4c1a97b12600345d77ea0082b20b4"))
(cfg
  test
  (define fx-b2048-p : String
    "d0e34d9bd99ef482f8684be234f4ac093b97cd79c3205223ecf110cffd600df9dba525f6b44172818e71be151e6fc880fc360d424e0c624eb2c0e065459197f277312ef5fc2e70dc580e7793dd44d67045e180e96819740fe8dadaf80bec3dd54cff6e3c0415b2d378c7b5c0874053caa55e88264ba4df1eaa4b226b7cda2215"))
(cfg
  test
  (define fx-b2048-q : String
    "db095ec40deefcc3d6244d7d352d88df7cd2e22710bd29542ca832129c7d0e71aa95cccf1997a8873a92439170f833154c08f9327d79568c454128aacc892e8a5275e9f4423974cd6a2fac96869215e9595a21aacac0ec133b9d9bf4d6d46f2e92d11e4c893371a9d8fdb8fdbd1e13e516fc98f82d1276902898dd4dfd9247ed"))
(cfg
  test
  (define fx-b2048-m0 : String
    "74555254a22ac16f1ac0ecf986089fe781d03f9ba339bfbf7e8a56ae39c14e95391731391c5d6a42d09c7ac6be92e24575808e4b687b4c7e90397c710d78feb53544e7d6ef2474e4dd12503a3893ee37cb346123ff160651f13e3a123fa551c28d51c6fd92b66df3779bbe3b62f9069120441324459907c50f7036b6367b2e9c681a4bae16ab4047d385bb74c70287cd6c634ba51972b7e0b88fe41aeb3949448281226fbfce9483a2470ec035842a2343e28fce94c5d58a98db98b37dd9d49daa29e6d83e47b052f2412e02ce311a3aff74bf1ac353fb06728c8c06deec37a3cb05480c73bdc2748f705fc1d39a7c0772e67754fc7a369ff11eabccd3066341"))
(cfg
  test
  (define fx-b2048-s0 : String
    "683f9edfbe2a7364ae32a57a7bed7131bf08c224088c6f3185145bf6550903570310236f8363ac9e3562547601110bcb85ae5baf2bcb4f2dc5e880e35e4c65d171b962ff4d2f9b3968c519ebbd95a94f5603886f5f02de6c1a59cc0cc6d3ada429187322323583f1a672881c5ac73e9fa1e37c152740d4b0ffbabe0bed9ecdc780bd630479788c9ae66fa3cbcec19f188816240f12062bddb3edbb0975b1aefbe89909966613eee7b614882b6f5f77a6e89e9c6a22caa277a90438b7235830aef06c3985a5d6d4884d75c3c9c07eeabfefe31034acd869e3dd384a11ebe1bc15cf450bf1155bf69dd602c761696123579b83fa5f423f49c99a1aa85881a0de40"))
(cfg
  test
  (define fx-b2048-m1 : String
    "47355d9b55913a97d9eaea312ab3a805c2befad29d676860a96d0d456c0bafe1380fcf9ee6da5bca96172605dec9aa1de3656bc6d60597e9b93cc4f14bc2aadc87c43cfb5e6cdf2251ac2b5581827fcbf48b1dd3b65c16d9fe231a59bd3558a99f4a91817bffb14d0495bc3f2dd6a26e3fdf1550f0da0bfa8120b6d5ba4dce42409d99acd9e4abc926720c8487b1320c7cef0effb731c30cb1318b7731d1e228fd20d762f60100103b4450fc10844b2f53a7d89f0f4ee06ab07b0d45539cd98d0adee06d8284117640c4ba84c46a7c9dd13e8d171f7d27084db19f4460d838f5e1e198ce633077c6639d40d151192f64b80fc348f0d159b13d2079b6b9b0a95f"))
(cfg
  test
  (define fx-b2048-s1 : String
    "31d54673b7aaa0af8dabf81f30415e72ec4541b8a96149fb62c937777a3099101c69190e56dc3fa198d0243afaa1d37cc4339a7de6eaf8529f8dc265f6f142d142bb21d4deecc279515090164d1a8d57bcffb57c9cb58292e7e3fd2e72adf77f6ad2d2847dcf010e5839ef7ae45759553e2aa075d38ceace1ddfb8690bdcc561d328cf9c7357a2d8c45f3f588e1924f3aa6d492aef36bbcb0805293085fac0a300fad871772608486b09ec19c1bdd753a07395fd66c0ace6cb8099f81a85bbf4772082905593ebfcaaa87dfbcc5f42e96cae8559b82534a20e41b8109142aeb98654f565d377393cddad7e30fb1b972d678c4d0e7692e6b9fe6990a1ed750a71"))
(cfg
  test
  (define fx-b2048-m2 : String
    "b2ba18b57d8ad3803bcdce4499ac348635b2d4fd94e7274edd09d950627fc61555e6ede6e7365b5867ddd6a8772af12e2d2ce896a3346131a303e70738e92bc3e3a0377ed2b66d52ecce98420ac20e048c34123ee15edfe1aa857cdd253009cd158b9b6c07c1e109244347a3783a8e1de7767ade79d77be4b5fbd8225a0f8a87ad09e2eb44b8f23b08daee67bd361f2ddcc0c07a4d121ed0f01bf9bb5b019efcdacf4e6aa973ed966f55a0651f0e4d0d71e1a3960a0100bd558c6fb9677eac97fb830bb0f18bcf5b6257b485bbfdb8afc55229656b99b1108a1f2b52c4e8b3fe6c0cbfb6d4f78178f8e8ab36fadfe049b7c0b1df7cd4a640bb4bd68a465f6070"))
(cfg
  test
  (define fx-b2048-s2 : String
    "b2ba18b57d8ad3803bcdce4499ac348635b2d4fd94e7274edd09d950627fc61555e6ede6e7365b5867ddd6a8772af12e2d2ce896a3346131a303e70738e92bc3e3a0377ed2b66d52ecce98420ac20e048c34123ee15edfe1aa857cdd253009cd158b9b6c07c1e109244347a3783a8e1de7767ade79d77be4b5fbd8225a0f8a87ad09e2eb44b8f23b08daee67bd361f2ddcc0c07a4d121ed0f01bf9bb5b019efcdacf4e6aa973ed966f55a0651f0e4d0d71e1a3960a0100bd558c6fb9677eac97fb830bb0f18bcf5b6257b485bbfdb8afc55229656b99b1108a1f2b52c4e8b3fe6c0cbfb6d4f78178f8e8ab36fadfe049b7c0b1df7cd4a640bb4bd68a465f6070"))
(cfg
  test
  (define fx-c3072-n : String
    "d89cfd61a31c76d3a652bbee61ffa725431896a4dc525512669938d89ac86b61345e56d385db5fdd7fa27dc0620a6f86facffb4f45934feee62fae58a53b18d89ad2da956a4ad9bf57582a103b82ef84e8e0e7fe0dfcacf512dec63d561e06060b88a8aeb4647e52c645b7eee424b705f18c22395df82775a6792845fa6f0348443ebf1a032fb7705b1ead4301413f0bba39d013c9b77ed3a0a804cbcc296d15e1c5a1f4d9e2baf019832cbf997daf20b5fc648f15b5f1c45f4261fd6fa12c41c0b6abe660e7885bb501738657b2ac16103156a5ca6a653bd3ab418a6fd6eeb8fd9596cc4cb1af1e9f18e3acc475a23aa172ba91ad9a7b181196676aae3bf84c54397e8178390814c834f10156c2e291596b95ddac2e8660f9400f820bf77f4f2b5dd47b2e98b5e2d5e5acc613186b2ed600aef62dae86f2f91dd4e83909beab58c476fd44d2efa8fd143afc759bf655509c431f4ff1de81fb075f377f5e631be8db73979954409ae3a208a86a8392425c6f494c4666c712e032a12054fb69d3"))
(cfg
  test
  (define fx-c3072-d : String
    "02ee6611ac2c88b84235a58c41fe183bcd6ca32f85a729dafa762aa10ce4e045f99d28a1eb00161e4dc992d7c7a06ecfa4cc196ccb7b176c1b0cc0fcf21ae3c453c1bd8eeca14d87e4c21ef42b90da0856f9d8bc20869d19b3e7ab4716ec635f56240c6d755ee6c46ed8274078e82adb0529c4df1426753dab79e5f63108cf8bb3f300d9e26802e5c255e7f009544f8f3da39ced39e901c536cbeab2699a0156c152cfe764e6da455337a0ec891e0edc102cac78d58017aa077b67a1340f3a4a10d60da6bf5bc242cf01387f977835805ba81d12799ebc2cf9dd00384044a88304d56161957dcd7e85d8bd26783a8ff3af34e37622611f5a4994b45bafb5db5021029f2e3ea8c782d7eda19bd9065cf244c6ecfeadcd85bca3aa72ef71084097613d070f5a08bc02bee2b6ea7fd7ce3c8721323d587d244372327fd7b90cd5478b178c000ce7191c4443fcb2d56c1e103021491f098d804df66f4dbf9fbb9c57581016870b1d4f3120f3f9675713ed9b1fa5fdd17e291f8bf8984948288da601"))
(cfg
  test
  (define fx-c3072-iqmp : String
    "82ccf490d9db16755cda1ef50c14fb75f09787ebb07fee55f0e7cdd347fbc463a3cec6196c8a78ae0bf1901f88a1eb6c6ec47bb87deb2e85cb7d7d06f0a6537f265a2f5f819810355ee4edb447ab68fe39342b84b27db2fae82f8963255c53e8c5e585a128520552a12cb9a83edf644fcb574d8acf895a547e7ad25e116ee6d44c147eaa6f8b21497ae465650106a73221ef7073935548130950b4f95d48101fb643d5d1f2a5aab4305ce2cbe6055a898199c4d7672c3110c0ef194f2a5908f0"))
(cfg
  test
  (define fx-c3072-p : String
    "f15c0b466cd0d250bc33f6a8cb1b1f16137ea3685633ccf4a1778bc1bea621d45279e29e6e71abdbe36cb21f1a15a652615287d76ca7f1fff37b198a298cf1e7106ce89aa1a4af04e36cf5c4b7554527209e37db910145f9ad52b5fac2bae2a2f24bf53c5338bc2370f4e0eabcd828bdda06ecc2443c1e38a202a1e7176fa81badddfc9f12e5f7e7dfd5772e825c8346195579c5be1b53f9853976fb00803cc5304d9caf21b54c2fb8bcb0d1bb5d67a8cad107a7562a22b1ce3f6797a1a93dbf"))
(cfg
  test
  (define fx-c3072-q : String
    "e5c0ac1ae0e4196cea719705ce4c8c81a1d71bbadcc56aabb88f26698a7ec2c27732fb67ecf14b943e31ed29cdb4b7228e255dbb34f4acba7cbf872a8f746b987872cc6a19d48bcf654dce4616df5aec5d13742498f96cf9b220e335a55dcaf6e948380b13c32ddb425ff244eea866cc775aaed471a2da0af314ac184bd54abdbef4ecf55b6897c5d49837f04e9a2796fec4c69e137f3dfc9e2e595edf40eeb91419767fbef117d6ac0fe11bd2d2fffcabb0246ead2c26352727776d1e82c0ed"))
(cfg
  test
  (define fx-c3072-m0 : String
    "694b957f5cfd58bb7e6e100de05a675851d987c75aa40bb00faedcd7b8416a253b07bcaee5b4af41dffb6322f5f166b9c9a686804c7e0e1bbc0c6d40d63fb29485df1979bacfeb53c23c0a58143daa8a447facaa096035d3c6019de2c6f0ecd08299307a225571ca0c1e3c332cb4c28cbf54eb5864b95d84ad87c8fc799e91144eeff8401e432ae1f79d0dff9fd31562a83240f3f7ecff1530d9a7b022d9fb2a8c6025f463e042e9fe29dde986ee4f3e0adbc0c1490bfa88f12c1693ff34b9050a37b1d8ee6ef886fca50c4b8029689d75a92c6739e729fb428930eec8bf075bb91dd5b1d4009db78ed714c54e6a0327473f6d7c3ec8304b7a9ce0f93eb03c92b7e063db610cf345d11e452e9573d9786208734a0d2ca7ead28a9d9eb2aa9dbd98bb98dfc40870be7b917c56172aac93bd5b773cb1e80cf6e109385806458b534699728ecee4c4297b9dac09bbe3c7ff0eb33fe3466839ffc8596b526f10293f286a837ffb08b45c7d6028fa9cf8dde27ab2a049a48e45d60edbf8080755d85e"))
(cfg
  test
  (define fx-c3072-s0 : String
    "c4cc5811a5d07b37cb6ff7fb508396b5c1f59ffb41df0095f324c26d03e4bad2192a0e15082b1eaf41a1b2db0f619014fbc70d903fb9f7f5c162fa5c28aca9a91c29304cfac31170e663d8ea029866db67bb5d7db51d16d867da6d376aec13e2920c1b5fb8cdc6970ca1a0d6e3f4be1f028bb6983648f5d165140bf8eebbd329e1cf342756c2b10eee4e98631cb0132ed6b71e88fe8ec86bdcbfd0e0c9dfb6b2192f36dbe78b5a4ffa57240979c04b62974bab95dcfba4fa062c99d8e7364bfef0742d810376b40cb663f3f5adc6f3a29267b0939c6b4eb582a920421ba571176f3bd6be1cde9ee089905cfb2749a1dca25f0a0012c5fa60b064df330acfef5a5a19154e7ae2663ec3f08f16a52bf4a2dd1581106dbf2b226cb65023daa4ae098c7babeba0dcc9edbe9198cd6793deeafef2d46a7470ba0a8d4dc60d3ec3625471b6df6f929e12002883c674f7526955f5a4649d9bf389c13ef36dca1bcbe4caa164b632c3fad39561f70dada7c57c9a26a139a2e09f0d2a6e53cb45789cd431"))
(cfg
  test
  (define fx-c3072-m1 : String
    "13c677a21866aee9bab817c1b0f5b3aff659b9e582111f24417bd401212da2f5f6a17ae96288f7b837772de920c9a0569c6f3978f83caacf93dae60222fea1dd22df037aed76dce137351cd910083e61b641911aaaec221a737230343ba0295aacabc15244c9a1dbc1ba1f61cb4aa24470b90cccdf5bd5d43a3e194c38d7e82409a192d919119725cc99e03a09d456deae74b95193a08927f9a7b46cac46266996d3c07f8ebf08d06d97877b086500bc4d35c92f7588f29b5341e6c700063b9a51e2b1e928cbc0d842e6e02b44fe41fe7afe44f8dc8d225bbcf2eeb880b0fd7fad45e240352e9789b9966ca62663cd4fd59138736deef695f089ee3043aca89123aa96754217aa84620f550b279fed2eab41b70dbe8681a91767fdbfe0143f423c98b52681379e7440e65567ffddca59cc204508f1005f5ca72a4eea61f01b84a65eaa2c20c4795a006365aa3ccfc80160e1a357b68d0a50b8d84f086b782abb8d3915192cfe80a0c807fda41f54a0ff3efc7d805f10261fdd855b47bf9c63b7"))
(cfg
  test
  (define fx-c3072-s1 : String
    "b8d125b744dd96e29112eaeb7433849f9540c2e369b195497239b46067aa5fca61e2dd293a91579efa6edc756fdf5ec2436b5a419e9bfbb8189a757e4f2c2afebc21b5b8c413b80651230b7b7d9cfe22512bb8557f9775914361e6c001e66b3c34bb67e4ba6995ab61449fba2eeb14176ad55364ad2762770d5258d81caf209c6357e21509d97215a05147ad74637dfadb0c943b0485e88a77ba052e32a6107a20138eaccd7b519586b252542f175f76cbf5c0d943e35904db8791bf316f60a27469147c64c118da323fa3f0d563a8cc5ecc48ffeba1c0220de8549c74bba3f0d10380ed2f6298d9da3add01becc951c550711c806a3929195e305aa95a1db3471d67acfd984d64dcd9ba1168333b239c7a6e4d189fe2b2f5ab751adfb6a27ca797bbdbabe69afdaada7b3d732be5a7514e853e324f6e0bff308198e569f536a83107b1d39a096a1f826a6f371b777d1372c50f0b8693d924a849aadc8455a5b312c96e04d4ea0648804057ad29ff5c9d6d7a7be6ca43813d1ce32faacc1f2dd"))
(cfg
  test
  (define fx-c3072-m2 : String
    "d89cfd61a31c76d3a652bbee61ffa725431896a4dc525512669938d89ac86b61345e56d385db5fdd7fa27dc0620a6f86facffb4f45934feee62fae58a53b18d89ad2da956a4ad9bf57582a103b82ef84e8e0e7fe0dfcacf512dec63d561e06060b88a8aeb4647e52c645b7eee424b705f18c22395df82775a6792845fa6f0348443ebf1a032fb7705b1ead4301413f0bba39d013c9b77ed3a0a804cbcc296d15e1c5a1f4d9e2baf019832cbf997daf20b5fc648f15b5f1c45f4261fd6fa12c41c0b6abe660e7885bb501738657b2ac16103156a5ca6a653bd3ab418a6fd6eeb8fd9596cc4cb1af1e9f18e3acc475a23aa172ba91ad9a7b181196676aae3bf84c54397e8178390814c834f10156c2e291596b95ddac2e8660f9400f820bf77f4f2b5dd47b2e98b5e2d5e5acc613186b2ed600aef62dae86f2f91dd4e83909beab58c476fd44d2efa8fd143afc759bf655509c431f4ff1de81fb075f377f5e631be8db73979954409ae3a208a86a8392425c6f494c4666c712e032a12054fb69d2"))
(cfg
  test
  (define fx-c3072-s2 : String
    "d89cfd61a31c76d3a652bbee61ffa725431896a4dc525512669938d89ac86b61345e56d385db5fdd7fa27dc0620a6f86facffb4f45934feee62fae58a53b18d89ad2da956a4ad9bf57582a103b82ef84e8e0e7fe0dfcacf512dec63d561e06060b88a8aeb4647e52c645b7eee424b705f18c22395df82775a6792845fa6f0348443ebf1a032fb7705b1ead4301413f0bba39d013c9b77ed3a0a804cbcc296d15e1c5a1f4d9e2baf019832cbf997daf20b5fc648f15b5f1c45f4261fd6fa12c41c0b6abe660e7885bb501738657b2ac16103156a5ca6a653bd3ab418a6fd6eeb8fd9596cc4cb1af1e9f18e3acc475a23aa172ba91ad9a7b181196676aae3bf84c54397e8178390814c834f10156c2e291596b95ddac2e8660f9400f820bf77f4f2b5dd47b2e98b5e2d5e5acc613186b2ed600aef62dae86f2f91dd4e83909beab58c476fd44d2efa8fd143afc759bf655509c431f4ff1de81fb075f377f5e631be8db73979954409ae3a208a86a8392425c6f494c4666c712e032a12054fb69d2"))
(cfg
  test
  (define fx-d2049-n : String
    "016ed5e8c2239fd70042c17b574b16fafaa46b1e642a8edade47b6e431bce8562e380edecdc7407e8e988e2f7247e3a9e5ec557c6d92b8b202a0d7b6c921e2ddf7c8f251887fce2c32b931eff91dafea0e79f0ff82eeac65c79fa141b3113ceae0d960a7934264096ef402349c23b0f6d1453b3885c95e9f099079a5b139b16a3ec2be89656b30c8506dae650c6576285fa69369a87ada404e8d0e1f0750bb380b907ab3f7eacb229c071eabd747291907e823f7a7d51229689b708b13781422912941913edc41833666e3ec41560a65f97c5ddebb94afa4f2352473345ed473ce3c7444a5f728587e21e6a8f1f3ad19dccf3192308561a5beb4af7e32c91ecedb"))
(cfg
  test
  (define fx-d2049-d : String
    "02589a2b0f1eb24be4216814d28e67ed1671d3395cc69a429a3ed0575ff359052ea72bfac338e58406cf768eca8d327b8b64d3ffc08b9d47d6738196e84a92ddfdf7dec63191ea9029a0c46b472ac1b5e322560494119fe87212e9a9833c23a5907e57c1bd0fd19557387463f7d30a335ab7ff196760021e181d05e9f9ae7bf04f4c174dc9f45759727f3a8abec28a592e3ef370cc9042b1a2689b0e7be10b9ab18920d114601a21a3c5c68cb046c96f047812f4f3f08b6afb780620f3c1f5f8ed78b4ae81b188d41541aa0114a6569fb8a36b3212851b4faa5f0f89c55e81c6cc9f09930d514fa1cf476b62ccac3c9f5c892f0fa1017228b3e74134b97ef991"))
(cfg
  test
  (define fx-d2049-iqmp : String
    "01398a8572c999179b86827cab2fc4438a6fe15d3f0a3f8f05fa22b5226d693e8d7fecd367743f057080fe59c3e583fc2854574c7f68eedd6de1c34d33412c5a59a5e1015e0e61eac51bfa882b9cd0c4f264710b56723b98142ce3ff1f8de8a023ddfe56e013a291ab3e5ddcf17c2a035d8788d9c7de84c1fcf4d74208e9c4aea2"))
(cfg
  test
  (define fx-d2049-p : String
    "019bc795462b94e9ce36945a00aed508e1a9825b8bb043cd7ecdce3c3eac84ef9028508f8145bf4fa8ba5c586126b3546f14e28e64efb5e4336dfc00321ec226b3d27159716c7e85c30637464757b5f330e7b30e01df5119303eddf6ebe2a4ff4fe3caa6af80e34d1b63abcd14a1b5ccac3a9cd4d3ec2183539dbfcca96f52bc17"))
(cfg
  test
  (define fx-d2049-q : String
    "e40f046ca894f711940cab6ebc4d08475ab2241410442fb0e25a636d53b4117f6c1cd6db214546a183e937f47ceb632af22ca5895f4c425b06f9104df5fe0974f9ad3927f3505eb5a350c94b9c9cc9d353c0badfbffdf90cd82a7200bb892637145b24f9c19be44f570b560f31660503e5bdfea76bbefca25eaf259873fb69dd"))
(cfg
  test
  (define fx-d2049-m0 : String
    "6e7a86a913e54b273d8ac9224a51b0e407c6c2b1c46f8a7de1e370b31d14658007092802354027bb4d894d7e7a7f8a897e3bf350ae163f74fee69b6b21906a1f338449b9bbef05cccce9c556448693b1b52cd128f6d51ebdd44788559639c5bc8fc27a98952d07661b285a7b12fa5182d49f34fddb1a172aa2c0933df58a2915d7487132308a446d43979550c2a5885c066d0790eaf3f5b9745ee6d9bae817df33ac296a53ae6aa419e67bd618d381afbe39509811daf91f3e3df4037e72b551bbb981f0c33292b6097ad8b27c17091af87ef5f30f946d723322cc42b85f9575293dd46f89a628707e2ec29944386482701948a0250e73f6151a1b8e6b16c7b2"))
(cfg
  test
  (define fx-d2049-s0 : String
    "2ab1c49c51d827c2c9228c33d26c997016aafb462f731665c746945476c7fbcde764794036f0887d5f1cf38adc0bd66819a081718c095331da8125263d097005cd65ac1d1512638a7c24bae04b8e9eb703e0c415c4ad5b0a88c31ee2334cee033c5b8a0e6fef389df8b382a251f35745fd2b0e7420ad59b4c1524db382767732a67cb29667f92f5703c2504ae57082644d54f04f79389e1f6419ebdf944d3e505637725c8f648d4bafeddce064392dc8d7d5ec6cab2c700a5a88688e2cb95673985552c24794a1f8dfa3413a80df9d25c9ae471b0688ba4f0d68b425ff3ed91d55e798c8f33d99d5f2b11fe58902206327ef2865364f3d1404a82d777b31e0c0"))
(cfg
  test
  (define fx-d2049-m1 : String
    "7f412ab175364952fa0f370021bde9fc645c9a9fdabb621837fec4a8d3cb9a5dc308c13786d066c79819ddcc8042729026342c805c7793c03888dd87af031ca59e71342a3a5116fd999c1bf6c179fe57d5e1ef287071566b53d23cabdcd6538ce5aefb0201e2e26a58413996cbfdd4224416f1240b8961a89aa7af70545269f3ee13e082c4f0236b8aa3a692160ae91d86a8ec90cac012e0dedb2d65656be90e0d55621ccd08d2dfdcd2a7314b7a5fd58c79b30d6e833474f3ad5c45ba7ef4a872d3aae2534abe021f5bdc8baba2103ee94fad83a50e0c7fd7a276dc360dbb4f7ccc1c1e7563eeafaccbcd7817f72c8191ab80b1ed41144a729f07a700a04c19"))
(cfg
  test
  (define fx-d2049-s1 : String
    "0c5c0de668ebe583437649ad604718b2efabeaee65cf97270f8d8346cd78326ba63a5e4083c37dc564b2e996b043e2974d16661845b93a71cebce91e89bc2af7e4deb410e20295b64b6b0c32025ae4d56c7db0a96d3ac2712336cbdb5a2c23b63b680fe307dc38c778ced328a03295c97936595aed535ccd8dbbfd83b7ffb180fc242efdd44f90d5fb0bd671292d99927df4447a6b096f15cce146215ee2e9687de6b3084975fae2bdf8397b16a5c71f86568bfa68e81790f2be2448cec547694aa375066996d96f00929575d5b599c0982fc685d60e74c3281db0fe962efd1c78d9c98f4cdd336a00ab7be844ba81e9de91a8c4429e30eb5b6d7ed2a11bef75"))
(cfg
  test
  (define fx-d2049-m2 : String
    "016ed5e8c2239fd70042c17b574b16fafaa46b1e642a8edade47b6e431bce8562e380edecdc7407e8e988e2f7247e3a9e5ec557c6d92b8b202a0d7b6c921e2ddf7c8f251887fce2c32b931eff91dafea0e79f0ff82eeac65c79fa141b3113ceae0d960a7934264096ef402349c23b0f6d1453b3885c95e9f099079a5b139b16a3ec2be89656b30c8506dae650c6576285fa69369a87ada404e8d0e1f0750bb380b907ab3f7eacb229c071eabd747291907e823f7a7d51229689b708b13781422912941913edc41833666e3ec41560a65f97c5ddebb94afa4f2352473345ed473ce3c7444a5f728587e21e6a8f1f3ad19dccf3192308561a5beb4af7e32c91eceda"))
(cfg
  test
  (define fx-d2049-s2 : String
    "016ed5e8c2239fd70042c17b574b16fafaa46b1e642a8edade47b6e431bce8562e380edecdc7407e8e988e2f7247e3a9e5ec557c6d92b8b202a0d7b6c921e2ddf7c8f251887fce2c32b931eff91dafea0e79f0ff82eeac65c79fa141b3113ceae0d960a7934264096ef402349c23b0f6d1453b3885c95e9f099079a5b139b16a3ec2be89656b30c8506dae650c6576285fa69369a87ada404e8d0e1f0750bb380b907ab3f7eacb229c071eabd747291907e823f7a7d51229689b708b13781422912941913edc41833666e3ec41560a65f97c5ddebb94afa4f2352473345ed473ce3c7444a5f728587e21e6a8f1f3ad19dccf3192308561a5beb4af7e32c91eceda"))
(cfg
  test
  (define fx-dup-n : String
    "c4ef72aa4206f709fa0756c61adb0894854d3b35bf73dd6dbcaa7f2d3a0254520f38515f4f110eacf6ca8ff3356f6adeed7e906a80e4d0270d5ee0013bd94632b70f7e3b7e123dc2480eb1c05438f064e134a40862ca9d460777396368dde419443640caaacb4b631bf84adfee65fc00c0d901c7d5046abd9497f2ef280d34c5695281de4b0c08c3b36067ab2ca8b665c93b50bf328e4c41edd73a04de179f20e2fd64a6a9b1ada7a5a913cc8a8546153c7fe09f767e3a581188cdae8273db6d90bd167ff97656addd2a494f763a6fe2b08845044abeee88ed4f7c663a340ad36d12d04d7729613d4ddcf5232d443d3dd2ecf35c5c315ae6f507ea16b8067821"))
(cfg
  test
  (define fx-dup-p : String
    "e088aa1e52b873340fdb3c7fdf1887b7841a4d5abbc4af5c2403a3a5cce4f84ad9f7f75f426e0549c621672722e1259260c9a76d5bde8263d97239963e710942cf9fe3f270b3f408fb85253bc944bf1c6a8dec221cc7004e098064d3344f86ab88f333193389f39e3be405d2ae290a24de0744e162cbd5f21f804efc22011c6f"))
(cfg
  test
  (define fx-composite-n : String
    "b19f276312693a154696b48e065199adffa9a851583ba15df28646463bc2be86fd7ee1062faf228053928350f9495ecd455b9f968fc8991baa66fcd34b97531e6721cef8ee108ead6d00e4104b941d9f3d44ed16b3d96cfb0cd3c296bb1b49ac4818fe4cd114966c94861a0f91aa145d6280206f8e9631a5dcb874fe05ae78c5ff34f34650ba18328b23d1dce37b1f718340f4382c4911432fbd5c2d39db9e17998fbc7416c06eac127366fcfa73bd04b18da0e9a32158da54fefd8c531b3b4d57d97861391796261acdaba3ac3fd6bf2bf407f0283d131f206ae128950643375385e48aae21b71f6718721ad344586ea13f1524bfb336a7671efcd55b839e71"))
(cfg
  test
  (define fx-composite-d : String
    "32d3a1a032790503688f207c91a7510c1ee02c0796f17d54165dc10740fb91acac265dfaf8b32b72c037693747166d37dd14825ec1a73bd4d456a31b4d82b068bf4747e428af793c7c38288ad72dbbaa410c93b18ee6754e8395a7159dd609a7707c226cd5d987cfeb52526bc9197bb95b41e1c63a6d95286ab827d636c6fdcce416f23bec2f6d075dd6b6153d35e391c24be3d7218a171dfdb7466240e34282085e729a980b731408850728fce4921f0fad18d2a457d7f6b026b196dacfb12d3ce0609dc3d7d3b227c96c3cab308587a68892d72510e6881b963a984a4caa18b212443b92e45416ab9f66359e1b479950d2c108447894dd9bb105014c569eaf"))
(cfg
  test
  (define fx-composite-iqmp : String
    "90132f6f17cb6311dd717afbec5a1751e7e16830c080cdcd03505f7bcdeba04fc3c2da02e60e5392ec46596148de88a3acacdb6fe79fce953aae6846e841af5f9c045e890910a0ed17939d75ed1710bcc23a8a4c51dc1a92a7a2c07284106377880fa4f70158bbf891032144b6a31bd05d31cd780d2d11cbe447719a527942dd"))
(cfg
  test
  (define fx-composite-p : String
    "c2b9c55a1a115a3fa1a048779fb494ee328b83bf397d688eb79fadd2abe9157ab8f772a97e7102e4faf75f0d9d69070a4944851b7971b94ff05cafed01da82dc53375d450471bc583e6c00ed132b1f524facfce549efc2f5c3c139193d959b10caf5c29a9021fa93f5a7b1e239aeaffcf2eb7c8d44badf0b889032486b503c13"))
(cfg
  test
  (define fx-composite-q : String
    "e98390394b34a55ddc6db08f72d07d195a565c192ed7a2ab92382d069af318418aa659534e38527ba7fa2b2adf91e177beac23645376e666c193b50dbd6d85c38e8d6792b72b2831ab379685c3670fd6ca28eca5604540421f746fb90e6fb065c2f7ea53abb04a08fc8c3d2fddaed5848525e36cced5f388495a5b19e7bec3eb"))
(cfg
  test
  (define fx-wide-n : String
    "02c7c1630c67ab6dc1d01ed3c1dc3769200221a24a324a6a45de6fe20f567f7f72dcdd88edf8639697b36183880451b65a89c097be231624ace4bd8e63c0cbf06df4a42796c2a04cedcd1bf44bc25fec73e488ade369695f189be495375cb001aaf177f54afe6aa214f2674c224c0c764606854f2a44372af31e645080da435eba65352ca25046369474ce3dc1bbffc959d9cdb9cc3156191dc2c76b6ec5ffb38090722937fad755c25932cef390f978f6096a2f670e4c7a4bdc7481a2202f79660580225da6251919ebaa21892060f32f8d03de7513211ba4ca4aa3ebb3a478bd6fe181eb7b959ce61560e6334866c347709f1ef2695a6fd33666d2060a11f6e1"))
(cfg
  test
  (define fx-wide-d : String
    "1e1b8dd94d3c58eef92308b19b6363a8c5364f836477b5e1a13c69db5cbd1572d22973dc9f24754f12f935c367ed5df19c009fda9ce8d7a1d1a63c12f7a998d0c9e7b4be019b1ecdf35e7299cecdd876798d178ff65a4cf9c1446cd473f1050d0a5c58edb46fe5cdcd88359600d20921c2ae5a702f050765d3dc09f4bd66daa78a28a84d8a95cb277369c5f89da210714ce241f1ee33388f819a708d03fef8bd944f5e3fbfac8b7c6ff707a91d42c7dfa1d63a7cb3b973372e5d131580c0e2e45062d6eb921149cd07bbce703bdfffb12738f82a3c4e45542d08db9b7e5be4f4effc31a53e4ae4232e4d370148a2c2d4005a4e6a3642c23bd784ce8c35e7bc2d"))
(cfg
  test
  (define fx-wide-iqmp : String
    "02c57b1a784bbc1729b24f442b8b84d2482e0d7a36edd798f8d9fd5ae9fbebe441391c3e4a42a427584e63a8e8ad2f106d97002b15a0ed91053fe686f6923796101d4456d6bae9db413f921062aa24d47dbc521ec2b9fcbdcd94bee5fc1cbf351b38c02ecf9a7b2eed8fd679e28821d0afd79525669c4cf1481909663f9328ceab"))
(cfg
  test
  (define fx-wide-p : String
    "0356f3e4cc98b95dba5cfcbf3142d204228d161e1e703784385929422b349937a7c130d8ff22c1f3b19096391ad74aad0e692a1746f4b6ada75743920198429fd402e53d12a49a386c56920fca243b81d8b7997642f35d1be1cdc06d47a862862c52eaf989d80c6d321e402272fad3660ba6c7e81afd34574dd08f6b533f53eaa5"))
(cfg
  test
  (define fx-wide-q : String
    "d51f474eff6e95185f6904a278840919e77ae28319eac69a2ef620a24906eeabf2ed8185d7c19ccc3ef9eeec0263dec627af7438bc772b7d9cf81a71c03223f53537e5e0e18ef3f2d05ee778d2278f79b38989893ae4196458c3de775a4a87886a44052aad49eff4c0080eb61befcdbaedd973b1c0c8da281b77c5e73977b28d"))
(cfg
  test
  (define fx-a2048-n-plus-2 : String
    "d5bc900a75340e61947f9fc2df54e5ca56f0a6eb9313e81fccd85aeb713b943908b33171939ef3cbcfaf50c5769007dcc74998d1b37c6164fcd373aee3d5711e4952eba30373d13507cb7711082c6cc795fc8431ec69059ba13260df22ac4f94741609db921b1fd5d16de1576d52d204cb23d3f1dd2a65aad864d5aa14ea65f9087920bb378303b76532d3ba82d0e8440d2e21b34928aaa464f98c89dcf8288d6a81dc361af3f281304ddc6b0659a2048b32d1af8e47122f54d6914052cc5f14c8e07178e7bbea1a13d36fb6084176f5a86582ad202d1e85676357843563a89036be809ea0dc31b3598159585b84a927dedc920f6f4d51f3cb41725c168242c5"))
(cfg
  test
  (define fx-a2048-d-plus-2 : String
    "0430de6e08bb497908f235f33c8b145063fee2babb0aa6622b1bfc1ecd1ed2722c3ecc4f6cf903bf5c041d6007b08c2995f880d3e5aae4faed1c2cb4f2f2c417486fc73ab48b0eda752cc4fc0113a8523effbc1d4e59e4b09f8d3ae5c419a5d78cb5f694eb49fbbb95dc94110f499b79e1da36288348904d7050fc3d4558b7eb94cd39be62223efd87c7bea6a24512b81a062491715f1cf200a973c7e463684e443c712054d8d90177ec75e973609e75273022aa3731914bf7b1af825e5bdf04dcfa67756972f970f38b786e8cef1e171ba550b12e7c29ef410aca9513f06ed624e0542ddc684a71c0f6bcc206e7319bfcf23310e3852785426942ef1ca3c6eb"))
(cfg
  test
  (define fx-a2048-iqmp-plus-1 : String
    "7c765456e827bc2cc1858ab413ed95c17601b305bf1eeca21b1c155d81bad0492bd8998ad7a4cd0fcebfa5f2ca04b4bf823a5df6147b18b322812116f55e4965c983aebcfb65ec0e11a910c20236f1da4412d7fefb51b1e6404f99c3de1d78dc77036521487cc7908f9e38130a4e5677aedda481181391dc0a0afa7a4dcd7e7e"))
(cfg
  test
  (define fx-a2048-p-plus-1 : String
    "ea5175f18ac022e87f7a6e7ba5ec8d624a972ffad7542980eee9e605866fff6872722dfde451536b6b5930b86d6534bb6811f1503eb6eb3e5c4e801878f7b2ed948af5453a4f547acbb8aa99d3cdd736f5a2239eed28a12fa2df8a7c93ab84e7571b72ef1335aeccd88bed098a8208a2217d922d1ae56f3e8ececa6b5a49be8a"))
(cfg
  test
  (define fx-sep-p : String
    "c000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000001"))
(cfg
  test
  (define fx-sep-below-q : String
    "c000000000000000000000000fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff"))
(cfg
  test
  (define fx-sep-below-n : String
    "9000000000000000000000000c000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff"))
(cfg
  test
  (define fx-sep-equal-q : String
    "c000000000000000000000001000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000001"))
(cfg
  test
  (define fx-sep-equal-n : String
    "9000000000000000000000000c000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000018000000000000000000000001000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000001"))
(cfg
  test
  (define fx-sep-above-q : String
    "c000000000000000000000001000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000003"))
(cfg
  test
  (define fx-sep-above-n : String
    "9000000000000000000000000c000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000030000000000000000000000001000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000003"))
(cfg
  test
  (define fx-floor-p : String
    "4000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000001"))
(cfg
  test
  (define fx-floor-q : String
    "4000010000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000001"))