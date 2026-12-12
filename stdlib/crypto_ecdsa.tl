;# Strict DER ECDSA verification over P-256 and P-384 (FIPS 186-5 section 6.4.2).
;#
;# `verify` accepts a validated `PublicKey`, the exact message, one hash and one
;# complete DER signature. It hashes the message once, with no raw-digest
;# overload, signing, or protocol policy; which curve and hash may be combined
;# is the caller's decision. A digest longer than the group order keeps its
;# leftmost octets and a shorter one is the integer it encodes. Valid high-S
;# signatures are accepted.
;#
;# PUBLIC INPUTS ONLY, VARIABLE TIME: verification runs on
;# `crypto_prime_curve`'s variable-time scalar and double-scalar arithmetic. No
;# private scalar or ECDH path calls this module. Fixed arrays and borrowed byte
;# views allocate nothing. Stack spills can retain public message, hash and
;# signature intermediates; this module handles no secrets and makes no
;# constant-time or whole-machine erasure claim.
;#
;# Usage: `(import stdlib.crypto_ecdsa)`
(import stdlib.byte_buf)
(import stdlib.crypto_p256 as p256)
(import stdlib.crypto_p384 as p384)
(import stdlib.crypto_prime_curve as prime_curve)
(import stdlib.crypto_sha256 as sha256)
(import stdlib.crypto_sha512 as sha512)
(import stdlib.iterator)

;: The supported named curves.
(defenum NamedCurve
  (Secp256r1)
  (Secp384r1))

;: The message hash of a signature.
(defenum EcdsaHash
  (EcdsaSha256)
  (EcdsaSha384))

;: A validated public key. Only `public-key-parse` can bind a point to a curve.
(defstruct PublicKey
  (curve NamedCurve (:opaque))
  (point prime_curve.PublicPoint (:opaque)))

;: A validated public key, or why the encoding is not one.
(defenum PublicKeyResult
  (:must-use)
  (PublicKeyOk PublicKey)
  (PublicKeyErr prime_curve.CurveError))

;: Valid, invalid (including malformed DER/range/infinity), or a message the
;: hash cannot take. Invalid signatures must never be treated as authenticated
;: messages.
(defenum EcdsaVerifyResult
  (:must-use)
  (EcdsaValid)
  (EcdsaInvalidSignature)
  (EcdsaHashFailure))

;: Internal right-aligned octets: an INTEGER, or a digest as an integer.
(defstruct EcdsaOctets
  (octets (Array u8 48))
  ;; The offset after a parsed INTEGER; 0 for a digest.
  (next i64))

;: Internal outcome of reading one INTEGER or hashing a message.
(defenum EcdsaOctetsResult
  (:must-use)
  (EcdsaOctetsOk EcdsaOctets)
  (EcdsaOctetsInvalid))

;: The curve's arithmetic parameters.
(define (parameters [curve : (& NamedCurve)]) : prime_curve.Curve
  (match curve
    [(Secp256r1) (p256.curve)]
    [(Secp384r1) (p384.curve)]))

;: A copy of the key's curve name.
(define (key-curve [key : (& PublicKey)]) : NamedCurve
  (match (& key.curve)
    [(Secp256r1) (Secp256r1)]
    [(Secp384r1) (Secp384r1)]))

;: A public key from exactly one SEC1 uncompressed point on `curve`.
(define (public-key-parse [curve : NamedCurve] [bytes : (& bytes)]) : PublicKeyResult
  (match (prime_curve.public-point-parse bytes (& (parameters (& curve))))
    [(PublicPointErr error) (PublicKeyErr error)]
    [(PublicPointOk point) (PublicKeyOk (PublicKey curve point))]))

;: Parse one positive, nonzero, minimally encoded INTEGER of at most `width`
;: octets. All cursor arithmetic is bounded before a byte is read or copied.
(define (ecdsa-der-integer [der : (& bytes)] [offset : i64] [width : i64]) : EcdsaOctetsResult
  (let
    [length : i64 (byte_buf.bytes-length der)]
    (when
      (or (< offset 0) (> offset (- length 2)))
      (return (EcdsaOctetsInvalid)))
    (when
      (!= (byte_buf.bytes-ref der offset) (cast 2 : u8))
      (return (EcdsaOctetsInvalid)))
    (let
      [count : i64 (cast (byte_buf.bytes-ref der (+ offset 1)) : i64)]
      [start : i64 (+ offset 2)]
      (when
        (or (< count 1) (> count (+ width 1)) (> count (- length start)))
        (return (EcdsaOctetsInvalid)))
      (let
        [first : u8 (byte_buf.bytes-ref der start)]
        [padding : i64
          (if (= first (cast 0 : u8))
            1
            0)]
        (when
          (or
            (>= first (cast 128 : u8))
            (and
              (= padding 1)
              (or
                (= count 1)
                (< (byte_buf.bytes-ref der (+ start 1)) (cast 128 : u8))))
            (> (- count padding) width))
          (return (EcdsaOctetsInvalid)))
        (let
          [octets : (Array u8 48) (make-array u8 48)]
          [used : i64 (- count padding)]
          (for [i (iterator.range 0 used)]
            (set!
              (array-ref octets (+ (- width used) i))
              (byte_buf.bytes-ref der (+ (+ start padding) i))))
          (EcdsaOctetsOk (EcdsaOctets octets (+ start count))))))))

;: The leftmost `width` octets of `digest`, or all of a shorter one as an
;: integer of `width` octets.
(define (digest-octets [digest : (& (Slice u8))] [width : i64]) : EcdsaOctets
  (let
    [octets : (Array u8 48) (make-array u8 48)]
    [used : i64
      (if (< (length digest) width)
        (length digest)
        width)]
    (for [i (iterator.range 0 used)]
      (set! (array-ref octets (+ (- width used) i)) (array-ref digest i)))
    (EcdsaOctets octets 0)))

;: Whether `[e/s]G + [r/s]Q` is affine with an x-coordinate congruent to r
;: modulo n, for `e` the digest and nonzero r and s.
(define (signature-equation?
  [key : (& PublicKey)]
  [digest : (& EcdsaOctets)]
  [r : (& prime_curve.Residue)]
  [s : (& prime_curve.Residue)]
  [curve : (& prime_curve.Curve)]) : bool
  (match (prime_curve.residue-from-bytes-reduced
    (__tl_bytes-view digest.octets 0 (* 4 curve.order.count))
    (& curve.order))
    [(ResidueErr _) false]
    [(ResidueOk e)
      (match (prime_curve.invert s (& curve.order))
        [(ResidueErr _) false]
        [(ResidueOk w)
          (match (prime_curve.point-to-public
            (&
              (prime_curve.public-double-mul
                (& (prime_curve.multiply (& e) (& w) (& curve.order)))
                (& (prime_curve.multiply r (& w) (& curve.order)))
                (& (prime_curve.point-from-public (& key.point) curve))
                curve))
            curve)
            [(PublicPointErr _) false]
            [(PublicPointOk point)
              ;; p < 2n on both curves, so one subtraction reduces x.
              (let
                [x : (Array u32 12)
                  (prime_curve.reduce-once
                    (prime_curve.from-montgomery (& point.x) (& curve.field))
                    (& curve.order))]
                [expected : (Array u32 12)
                  (prime_curve.from-montgomery r (& curve.order))]
                (= (prime_curve.limbs-compare (& x) (& expected)) 0))])])]))

;: The scalar in [1, n-1] that the octets encode.
(define (scalar-from-octets
  [value : (& EcdsaOctets)]
  [curve : (& prime_curve.Curve)]) : prime_curve.ResidueResult
  (prime_curve.nonzero-from-bytes
    (__tl_bytes-view value.octets 0 48)
    (& curve.order)))

;: Hash `message` and keep the octets that form `e` for `width`-octet scalars.
(define (hash-message
  [hash : (& EcdsaHash)]
  [message : (& bytes)]
  [width : i64]) : EcdsaOctetsResult
  (match hash
    [(EcdsaSha256)
      (match (sha256.digest message)
        [(Sha256FinalizeErr _) (EcdsaOctetsInvalid)]
        [(Sha256FinalizeOk digest)
          (EcdsaOctetsOk (digest-octets (& digest.octets) width))])]
    [(EcdsaSha384)
      (match (sha512.sha384 message)
        [(Sha384Err _) (EcdsaOctetsInvalid)]
        [(Sha384Ok digest)
          (EcdsaOctetsOk (digest-octets (& digest.octets) width))])]))

;: Verify the exact message with `hash` and a validated public key. Accept
;: exactly SEQUENCE { INTEGER r, INTEGER s }, with short lengths, canonical
;: positive integers in 1..n-1, and no trailing element or byte. Structural
;: rejection precedes hashing and all scalar/point arithmetic.
(define (verify
  [key : (& PublicKey)]
  [hash : EcdsaHash]
  [message : (& message bytes)]
  [signature : (& signature bytes)]) : EcdsaVerifyResult
  (let
    [length : i64 (byte_buf.bytes-length signature)]
    [curve (parameters (& key.curve))]
    [width : i64 (* 4 curve.order.count)]
    ;; Both maximum lengths fit the short DER form.
    (when
      (or (< length 8) (> length (+ 8 (* 2 width))))
      (return (EcdsaInvalidSignature)))
    (when
      (or
        (!= (byte_buf.bytes-ref signature 0) (cast 0x30 : u8))
        (!= (cast (byte_buf.bytes-ref signature 1) : i64) (- length 2)))
      (return (EcdsaInvalidSignature)))
    (match (ecdsa-der-integer signature 2 width)
      [(EcdsaOctetsInvalid) (EcdsaInvalidSignature)]
      [(EcdsaOctetsOk r-octets)
        (match (ecdsa-der-integer signature r-octets.next width)
          [(EcdsaOctetsInvalid) (EcdsaInvalidSignature)]
          [(EcdsaOctetsOk s-octets)
            (when (!= s-octets.next length) (return (EcdsaInvalidSignature)))
            (match (scalar-from-octets (& r-octets) (& curve))
              [(ResidueErr _) (EcdsaInvalidSignature)]
              [(ResidueOk r)
                (match (scalar-from-octets (& s-octets) (& curve))
                  [(ResidueErr _) (EcdsaInvalidSignature)]
                  [(ResidueOk s)
                    (match (hash-message (& hash) message width)
                      [(EcdsaOctetsInvalid) (EcdsaHashFailure)]
                      [(EcdsaOctetsOk digest)
                        (if (signature-equation?
                          key
                          (& digest)
                          (& r)
                          (& s)
                          (& curve))
                          (EcdsaValid)
                          (EcdsaInvalidSignature))])])])])])))