;# P-256 (secp256r1) parameters and public points.
;#
;# `curve` supplies `crypto_prime_curve`'s public, variable-time arithmetic with
;# the P-256 constants; that module's header states the contract. The constants
;# are also the fixed-work ladder's in `crypto_p256_secret`, which owns every
;# secret-scalar path. This module takes public inputs only.
;#
;# `P256PublicPoint` is the eight-limb affine point that ladder reads and
;# writes. `public-point-parse` accepts exactly the 65-byte SEC1 uncompressed
;# form `0x04 || X || Y` with canonical coordinates on the curve, the complete
;# check a received ECDH share needs.
;#
;# Usage: internal TLS/X.509 cryptography modules.
(import stdlib.byte_buf)
(import stdlib.crypto_prime_curve as prime_curve)
(import stdlib.iterator)

;: An element of GF(p) in Montgomery form: `a * 2^256 mod p`, fully reduced, as
;: eight little-endian base-2^32 limbs.
(defstruct P256Field
  (limbs (Array u32 8)))

;: A validated affine public point: canonical, on the curve, not the identity.
(defstruct P256PublicPoint
  (x P256Field)
  (y P256Field))

;: A validated public point, or why the input is not one.
(defenum ResultP256PublicPoint
  (:must-use)
  (OkP256PublicPoint P256PublicPoint)
  (ErrP256PublicPoint prime_curve.CurveError))

;: One modulus and its Montgomery parameters.
(defstruct P256Modulus
  (limbs (Array u32 8))
  ;; 2^512 mod m, in normal form.
  (r-squared (Array u32 8))
  ;; -m^-1 mod 2^32.
  (n0 u64))

;: The field prime p = 2^256 - 2^224 + 2^192 + 2^96 - 1 (SP 800-186 3.2.1.3).
(define (field-limbs) : (Array u32 8)
  (array
    0xffffffff
    0xffffffff
    0xffffffff
    0x00000000
    0x00000000
    0x00000000
    0x00000001
    0xffffffff))

;: The field prime and its Montgomery parameters.
(define (field-modulus) : P256Modulus
  (P256Modulus
    (field-limbs)
    (array
      0x00000003
      0x00000000
      0xffffffff
      0xfffffffb
      0xfffffffe
      0xffffffff
      0xfffffffd
      0x00000004)
    (cast 1 : u64)))

;: The group order
;: n = 0xffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551.
(define (order-modulus) : P256Modulus
  (P256Modulus
    (array
      0xfc632551
      0xf3b9cac2
      0xa7179e84
      0xbce6faad
      0xffffffff
      0xffffffff
      0x00000000
      0xffffffff)
    (array
      0xbe79eea2
      0x83244c95
      0x49bd6fa6
      0x4699799c
      0x2b6bec59
      0x2845b239
      0xf3d95620
      0x66e12d94)
    (cast 0xee00bc4f : u64)))

;: 2^256 mod p: the field's one in Montgomery form.
(define (field-one-limbs) : (Array u32 8)
  (array
    0x00000001
    0x00000000
    0x00000000
    0xffffffff
    0xffffffff
    0xffffffff
    0xfffffffe
    0x00000000))

;: b = 0x5ac635d8aa3a93e7b3ebbd55769886bc651d06b0cc53b0f63bce3c3e27d2604b,
;: in Montgomery form.
(define (b-limbs) : (Array u32 8)
  (array
    0x29c4bddf
    0xd89cdf62
    0x78843090
    0xacf005cd
    0xf7212ed6
    0xe5a220ab
    0x04874834
    0xdc30061d))

;: The generator's affine coordinates in Montgomery form:
;: Gx = 0x6b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296,
;: Gy = 0x4fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5.
(define (gx-limbs) : (Array u32 8)
  (array
    0x18a9143c
    0x79e730d4
    0x5fedb601
    0x75ba95fc
    0x77622510
    0x79fb732b
    0xa53755c6
    0x18905f76))

;: The generator's y-coordinate in Montgomery form (see Gx).
(define (gy-limbs) : (Array u32 8)
  (array
    0xce95560a
    0xddf25357
    0xba19e45c
    0x8b4ab8e4
    0xdd21f325
    0xd2e88688
    0x25885d85
    0x8571ff18))

;: `modulus` at `crypto_prime_curve`'s shared width.
(define (widen-modulus [modulus : (& P256Modulus)]) : prime_curve.Modulus
  (prime_curve.Modulus
    (prime_curve.widen (& modulus.limbs))
    (prime_curve.widen (& modulus.r-squared))
    modulus.n0
    8))

;: Eight limbs as a residue at `crypto_prime_curve`'s shared width.
(define (widen-limbs [limbs : (& (Array u32 8))]) : prime_curve.Residue
  (prime_curve.Residue (prime_curve.widen limbs)))

;: The eight limbs a P-256 residue occupies.
(define (narrow [a : (& prime_curve.Residue)]) : P256Field
  (let
    [limbs : (Array u32 8) (make-array u32 8)]
    (for [i (iterator.range 0 8)]
      (set! (array-ref limbs i) (array-ref a.limbs i)))
    (P256Field limbs)))

;: The P-256 parameters for `crypto_prime_curve`.
(define (curve) : prime_curve.Curve
  (prime_curve.Curve
    (widen-modulus (& (field-modulus)))
    (widen-modulus (& (order-modulus)))
    (widen-limbs (& (field-one-limbs)))
    (widen-limbs (& (b-limbs)))
    (widen-limbs (& (gx-limbs)))
    (widen-limbs (& (gy-limbs)))))

;: The NIST generator G.
(define (point-generator) : P256PublicPoint
  (P256PublicPoint (P256Field (gx-limbs)) (P256Field (gy-limbs))))

;: A validated public point from exactly the 65 bytes `0x04 || X || Y`.
(define (public-point-parse [bytes : (& bytes)]) : ResultP256PublicPoint
  (match (prime_curve.public-point-parse bytes (& (curve)))
    [(PublicPointErr error) (ErrP256PublicPoint error)]
    [(PublicPointOk point)
      (OkP256PublicPoint
        (P256PublicPoint (narrow (& point.x)) (narrow (& point.y))))]))

;: The 65-byte SEC1 uncompressed encoding `0x04 || X || Y`.
(define (public-point-to-bytes [a : P256PublicPoint]) : byte_buf.ByteBuf
  (prime_curve.public-point-to-bytes
    (&
      (prime_curve.PublicPoint
        (widen-limbs (& a.x.limbs))
        (widen-limbs (& a.y.limbs))))
    (& (curve))))