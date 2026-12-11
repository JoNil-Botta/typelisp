;# Public-input arithmetic for the NIST prime curves P-256 and P-384.
;#
;# One implementation of Montgomery arithmetic, complete projective point
;# formulas and the strict SEC1 uncompressed point codec serves both curves; a
;# `Curve` value supplies the parameters. `crypto_p256.curve` and
;# `crypto_p384.curve` build the only two supported ones. Every formula assumes
;# what they share: a short Weierstrass curve with `a = -3` and cofactor 1.
;#
;# PUBLIC INPUTS ONLY, VARIABLE TIME. Everything here branches on operand
;# values: final subtractions, comparisons, and `public-double-mul`'s scalar
;# bits. That is sound for a signature, a digest or a received public key. A
;# private key or any other secret scalar must never reach this module;
;# `crypto_p256_secret` has the fixed-work multiplication for those.
;#
;# Representation. A value below a modulus `m` of `count` limbs is twelve
;# little-endian base-2^32 limbs, zero from limb `count` up. A `Residue` holds
;# the Montgomery form `a * 2^(32 count) mod m`, always fully reduced; a bare
;# `(Array u32 12)` is a normal form. Products and carries use `u64` and depend
;# on no overflow, host endianness, allocation or platform provider.
;#
;# Points use homogeneous projective coordinates `(X : Y : Z)` and the complete
;# addition and doubling formulas of Renes, Costello and Batina, "Complete
;# addition formulas for prime order elliptic curves" (EUROCRYPT 2016),
;# Algorithms 4 and 6. They have no exceptional inputs: the identity
;# `(0 : 1 : 0)`, a point and its inverse, and equal points all take the same
;# steps.
;#
;# `public-point-parse` accepts exactly `0x04 || X || Y` with canonical
;# `X, Y < p` on the curve. With cofactor 1 such a point lies in the prime-order
;# subgroup, so this partial validation (NIST SP 800-186 D.1.1; SP 800-56A
;# Rev. 3 5.6.2.3.4) is complete and computing `[n]Q` adds nothing.
;#
;# Usage: internal TLS/X.509 cryptography modules.
(import stdlib.byte_buf)
(import stdlib.iterator)

;: Why an encoding or operand was rejected.
(defenum CurveErrorKind
  ;; An input has the wrong byte length.
  (InvalidLength)
  ;; A canonical element is required and the value is at least the modulus.
  (NonCanonical)
  ;; The caller asked for a nonzero value and the input is zero.
  (Zero)
  ;; A SEC1 point does not start with the uncompressed prefix 0x04.
  (InvalidPrefix)
  ;; The coordinates do not satisfy y^2 = x^3 - 3x + b.
  (NotOnCurve)
  ;; The point at infinity where an affine point is required.
  (Infinity))

;: A rejection and the input offset or length it concerns.
(defstruct CurveError
  (kind CurveErrorKind)
  (offset i64))

;: An element of Z/mZ in Montgomery form.
(defstruct Residue
  (limbs (Array u32 12)))

;: An odd prime modulus and its Montgomery parameters.
(defstruct Modulus
  (limbs (Array u32 12))
  ;; 2^(64 count) mod m, in normal form.
  (r-squared (Array u32 12))
  ;; -m^-1 mod 2^32.
  (n0 u64)
  ;; Limbs of m: 8 or 12.
  (count i64))

;: Curve parameters: the field prime p, the group order n, and 1, b and the
;: generator's affine coordinates modulo p.
(defstruct Curve
  (field Modulus)
  (order Modulus)
  (one Residue)
  (b Residue)
  (gx Residue)
  (gy Residue))

;: A point in homogeneous projective coordinates; the identity is (0 : 1 : 0).
(defstruct Point
  (x Residue)
  (y Residue)
  (z Residue))

;: An affine point other than the identity. `public-point-parse` returns only
;: canonical coordinates on the curve.
(defstruct PublicPoint
  (x Residue)
  (y Residue))

;: A parsed or computed residue, or why there is none.
(defenum ResidueResult
  (:must-use)
  (ResidueOk Residue)
  (ResidueErr CurveError))

;: A validated public point, or why the input is not one.
(defenum PublicPointResult
  (:must-use)
  (PublicPointOk PublicPoint)
  (PublicPointErr CurveError))

;: The low 32 bits of a u64: one limb.
(define limb-mask : u64
  0xffffffff)

;; --- limb arithmetic ---------------------------------------------------------
;: Extend a curve's own limbs to the shared width.
(define (widen [source : (& (Slice u32))]) : (Array u32 12)
  (let
    [out : (Array u32 12) (make-array u32 12)]
    (for [i (iterator.range 0 (length source))]
      (set! (array-ref out i) (array-ref source i)))
    out))

;: -1, 0 or 1 as `a` is below, equal to or above `b`.
(define (limbs-compare [a : (& (Array u32 12))] [b : (& (Array u32 12))]) : i64
  (let
    [index : i64 11]
    (while (>= index 0)
      (when
        (!= (array-ref a index) (array-ref b index))
        (return
          (if (> (array-ref a index) (array-ref b index))
            1
            -1)))
      (set! index (- index 1)))
    0))

;: Whether every limb is zero.
(define (limbs-zero? [a : (& (Array u32 12))]) : bool
  (let
    [bits : u32 0]
    (for [i (iterator.range 0 12)]
      (set! bits (bit-or bits (array-ref a i))))
    (= bits (cast 0 : u32))))

;: `a -= b` over `count` limbs; return whether it borrowed.
(define (limbs-sub!
  [a : (&mut (Array u32 12))]
  [b : (& (Array u32 12))]
  [count : i64]) : bool
  (let
    [borrow : u64 0]
    (for [i (iterator.range 0 count)]
      (let
        [difference : u64
          (-
            (- (cast (array-ref a i) : u64) (cast (array-ref b i) : u64))
            borrow)]
        (set! (array-ref a i) (cast (bit-and difference limb-mask) : u32))
        (set! borrow (shr difference 63))))
    (!= borrow (cast 0 : u64))))

;: `a += b` over `count` limbs; return whether it carried.
(define (limbs-add!
  [a : (&mut (Array u32 12))]
  [b : (& (Array u32 12))]
  [count : i64]) : bool
  (let
    [carry : u64 0]
    (for [i (iterator.range 0 count)]
      (let
        [sum : u64
          (+
            (+ (cast (array-ref a i) : u64) (cast (array-ref b i) : u64))
            carry)]
        (set! (array-ref a i) (cast (bit-and sum limb-mask) : u32))
        (set! carry (shr sum 32))))
    (!= carry (cast 0 : u64))))

;: Bit `bit` (0 = least significant) of a normal form.
(define (limbs-bit? [a : (& (Array u32 12))] [bit : i64]) : bool
  (!=
    (bit-and
      (shr (cast (array-ref a (/ bit 32)) : u64) (% bit 32))
      (cast 1 : u64))
    (cast 0 : u64)))

;: The `4 count` big-endian bytes at `offset` as a normal form, not reduced.
(define (limbs-from-bytes [bytes : (& bytes)] [offset : i64] [count : i64]) : (Array
    u32
    12)
  (let
    [out : (Array u32 12) (make-array u32 12)]
    (for [i (iterator.range 0 (* 4 count))]
      (let
        [limb : i64 (- (- count 1) (/ i 4))]
        (set!
          (array-ref out limb)
          (bit-or
            (shl (array-ref out limb) (cast 8 : u32))
            (cast (byte_buf.bytes-ref bytes (+ offset i)) : u32)))))
    out))

;: `a mod m` for a normal form `a < 2m`.
(define (reduce-once [a : (Array u32 12)] [modulus : (& Modulus)]) : (Array
    u32
    12)
  (when
    (>= (limbs-compare (& a) (& modulus.limbs)) 0)
    (let
      [_ (limbs-sub! (&mut a) (& modulus.limbs) modulus.count)]
      unit))
  a)

;; --- residues ----------------------------------------------------------------
;: `a + b mod m`. The sum is below 2m, so one subtraction reduces it; when it
;: carried out of the top limb, that subtraction borrows the carry back.
(define (add [a : (& Residue)] [b : (& Residue)] [modulus : (& Modulus)]) : Residue
  (let
    [out : (Array u32 12) a.limbs]
    (when
      (or
        (limbs-add! (&mut out) (& b.limbs) modulus.count)
        (>= (limbs-compare (& out) (& modulus.limbs)) 0))
      (let
        [_ (limbs-sub! (&mut out) (& modulus.limbs) modulus.count)]
        unit))
    (Residue out)))

;: `a - b mod m`.
(define (subtract [a : (& Residue)] [b : (& Residue)] [modulus : (& Modulus)]) : Residue
  (let
    [out : (Array u32 12) a.limbs]
    (when
      (limbs-sub! (&mut out) (& b.limbs) modulus.count)
      (let
        [_ (limbs-add! (&mut out) (& modulus.limbs) modulus.count)]
        unit))
    (Residue out)))

;: Montgomery product `a * b * 2^(-32 count) mod m` for `a, b < m` (CIOS). Each
;: accumulator word holds one 32-bit limb between steps, so every u64 sum is at
;: most (2^32 - 1)^2 + 2 * (2^32 - 1) = 2^64 - 1. The accumulator stays below
;: 2m, so its top word is 0 or 1 and one subtraction reduces it.
(define (mont-mul
  [a : (& (Array u32 12))]
  [b : (& (Array u32 12))]
  [modulus : (& Modulus)]) : (Array u32 12)
  (let
    [t : (Array u64 12) (make-array u64 12)]
    [top : u64 0]
    [count : i64 modulus.count]
    (for [i (iterator.range 0 count)]
      (let
        [factor : u64 (cast (array-ref b i) : u64)]
        [first : u64
          (+ (array-ref t 0) (* (cast (array-ref a 0) : u64) factor))]
        [carry : u64 (shr first 32)]
        [q : u64 (bit-and (* (bit-and first limb-mask) modulus.n0) limb-mask)]
        [reduction-carry : u64
          (shr
            (+
              (bit-and first limb-mask)
              (* q (cast (array-ref modulus.limbs 0) : u64)))
            32)]
        (for [j (iterator.range 1 count)]
          (let
            [product : u64
              (+
                (+ (array-ref t j) (* (cast (array-ref a j) : u64) factor))
                carry)]
            [reduced : u64
              (+
                (+
                  (bit-and product limb-mask)
                  (* q (cast (array-ref modulus.limbs j) : u64)))
                reduction-carry)]
            (set! carry (shr product 32))
            (set! (array-ref t (- j 1)) (bit-and reduced limb-mask))
            (set! reduction-carry (shr reduced 32))))
        (let
          [last : u64 (+ (+ top carry) reduction-carry)]
          (set! (array-ref t (- count 1)) (bit-and last limb-mask))
          (set! top (shr last 32)))))
    (let
      [out : (Array u32 12) (make-array u32 12)]
      (for [i (iterator.range 0 count)]
        (set! (array-ref out i) (cast (array-ref t i) : u32)))
      (when
        (or
          (!= top (cast 0 : u64))
          (>= (limbs-compare (& out) (& modulus.limbs)) 0))
        (let
          [_ (limbs-sub! (&mut out) (& modulus.limbs) count)]
          unit))
      out)))

;: `a * b mod m`.
(define (multiply [a : (& Residue)] [b : (& Residue)] [modulus : (& Modulus)]) : Residue
  (Residue (mont-mul (& a.limbs) (& b.limbs) modulus)))

;: The normal form 1.
(define (limbs-one) : (Array u32 12)
  (let
    [out : (Array u32 12) (make-array u32 12)]
    (set! (array-ref out 0) (cast 1 : u32))
    out))

;: The residue of a normal form `a < m`.
(define (to-montgomery [a : (& (Array u32 12))] [modulus : (& Modulus)]) : Residue
  (Residue (mont-mul a (& modulus.r-squared) modulus)))

;: The normal form of a residue.
(define (from-montgomery [a : (& Residue)] [modulus : (& Modulus)]) : (Array
    u32
    12)
  (let
    [one : (Array u32 12) (limbs-one)]
    (mont-mul (& a.limbs) (& one) modulus)))

;: The inverse `a^(m-2)` of a nonzero residue modulo the prime m; zero has none.
(define (invert [a : (& Residue)] [modulus : (& Modulus)]) : ResidueResult
  (if (limbs-zero? (& a.limbs))
    (ResidueErr (CurveError (Zero) 0))
    (let
      [exponent : (Array u32 12) modulus.limbs]
      [one : (Array u32 12) (limbs-one)]
      [result : Residue (to-montgomery (& one) modulus)]
      [bit : i64 (- (* 32 modulus.count) 1)]
      ;; m exceeds 2, so neither subtraction borrows out of the top limb.
      (let
        [_ (limbs-sub! (&mut exponent) (& one) modulus.count)]
        [_ (limbs-sub! (&mut exponent) (& one) modulus.count)]
        unit)
      (while (>= bit 0)
        (set! result (multiply (& result) (& result) modulus))
        (when
          (limbs-bit? (& exponent) bit)
          (set! result (multiply (& result) a modulus)))
        (set! bit (- bit 1)))
      (ResidueOk result))))

;: The canonical element, below m, in the `4 count` big-endian bytes of `bytes`
;: at `offset`; 0 is allowed.
(define (residue-from-bytes
  [bytes : (& bytes)]
  [offset : i64]
  [modulus : (& Modulus)]) : ResidueResult
  (let
    [width : i64 (* 4 modulus.count)]
    [size : i64 (byte_buf.bytes-length bytes)]
    (when
      (or (< offset 0) (> offset size) (< (- size offset) width))
      (return (ResidueErr (CurveError (InvalidLength) size))))
    (let
      [value : (Array u32 12) (limbs-from-bytes bytes offset modulus.count)]
      (if (>= (limbs-compare (& value) (& modulus.limbs)) 0)
        (ResidueErr (CurveError (NonCanonical) offset))
        (ResidueOk (to-montgomery (& value) modulus))))))

;: As `residue-from-bytes` at offset 0, but in [1, m-1], as ECDSA's r and s must
;: be.
(define (nonzero-from-bytes [bytes : (& bytes)] [modulus : (& Modulus)]) : ResidueResult
  (match (residue-from-bytes bytes 0 modulus)
    [(ResidueErr error) (ResidueErr error)]
    [(ResidueOk value)
      (if (limbs-zero? (& value.limbs))
        (ResidueErr (CurveError (Zero) 0))
        (ResidueOk value))]))

;: The residue of the `4 count` big-endian bytes of `bytes` at offset 0, reduced
;: modulo m. Both group orders exceed half their limb range, so one subtraction
;: reduces, as FIPS 186-5 section 6.4.2 needs to turn a digest into `e`.
(define (residue-from-bytes-reduced [bytes : (& bytes)] [modulus : (& Modulus)]) : ResidueResult
  (let
    [size : i64 (byte_buf.bytes-length bytes)]
    (if (!= size (* 4 modulus.count))
      (ResidueErr (CurveError (InvalidLength) size))
      (let
        [value : (Array u32 12)
          (reduce-once (limbs-from-bytes bytes 0 modulus.count) modulus)]
        (ResidueOk (to-montgomery (& value) modulus))))))

;: Append a residue's canonical `4 count` big-endian bytes to `out`.
(define (push-residue
  [out : byte_buf.ByteBuf]
  [a : (& Residue)]
  [modulus : (& Modulus)]) : byte_buf.ByteBuf
  (let
    [value : (Array u32 12) (from-montgomery a modulus)]
    [from-end : i64 (- (* 4 modulus.count) 1)]
    (while (>= from-end 0)
      (set!
        out
        (byte_buf.push
          out
          (cast
            (bit-and
              (shr
                (cast (array-ref value (/ from-end 4)) : u64)
                (* (% from-end 4) 8))
              (cast 255 : u64))
            : u8)))
      (set! from-end (- from-end 1)))
    out))

;; --- points ------------------------------------------------------------------
;: The identity (point at infinity), (0 : 1 : 0).
(define (point-identity [curve : (& Curve)]) : Point
  (Point
    (Residue (make-array u32 12))
    (Residue curve.one.limbs)
    (Residue (make-array u32 12))))

;: The projective form (x : y : 1) of an affine point.
(define (point-from-public [a : (& PublicPoint)] [curve : (& Curve)]) : Point
  (Point (Residue a.x.limbs) (Residue a.y.limbs) (Residue curve.one.limbs)))

;: The generator G.
(define (generator [curve : (& Curve)]) : PublicPoint
  (PublicPoint (Residue curve.gx.limbs) (Residue curve.gy.limbs)))

;: `3a mod m`.
(define (triple [a : (& Residue)] [modulus : (& Modulus)]) : Residue
  (add (& (add a a modulus)) a modulus))

;: Complete addition (RCB 2016, Algorithm 4 for a = -3): correct for every pair
;: of points, the identity, inverses and equal points included.
(define (point-add [a : (& Point)] [b : (& Point)] [curve : (& Curve)]) : Point
  (let
    [m (& curve.field)]
    [xx (multiply (& a.x) (& b.x) m)]
    [yy (multiply (& a.y) (& b.y) m)]
    [zz (multiply (& a.z) (& b.z) m)]
    [xy-pairs
      (subtract
        (& (multiply (& (add (& a.x) (& a.y) m)) (& (add (& b.x) (& b.y) m)) m))
        (& (add (& xx) (& yy) m))
        m)]
    [yz-pairs
      (subtract
        (& (multiply (& (add (& a.y) (& a.z) m)) (& (add (& b.y) (& b.z) m)) m))
        (& (add (& yy) (& zz) m))
        m)]
    [xz-pairs
      (subtract
        (& (multiply (& (add (& a.x) (& a.z) m)) (& (add (& b.x) (& b.z) m)) m))
        (& (add (& xx) (& zz) m))
        m)]
    [zz3 (triple (& zz) m)]
    [bzz3
      (triple
        (& (subtract (& xz-pairs) (& (multiply (& curve.b) (& zz) m)) m))
        m)]
    [bxz3
      (triple
        (&
          (subtract
            (& (multiply (& curve.b) (& xz-pairs) m))
            (& (add (& zz3) (& xx) m))
            m))
        m)]
    (combine
      (& (subtract (& yy) (& bzz3) m))
      (& (add (& yy) (& bzz3) m))
      (& (subtract (& (triple (& xx) m)) (& zz3) m))
      (& bxz3)
      (& xy-pairs)
      (& yz-pairs)
      m)))

;: The last step of `point-add`, from its products of coordinate pairs.
(define (combine
  [yy-minus : (& Residue)]
  [yy-plus : (& Residue)]
  [xx3-minus-zz3 : (& Residue)]
  [bxz3 : (& Residue)]
  [xy-pairs : (& Residue)]
  [yz-pairs : (& Residue)]
  [m : (& Modulus)]) : Point
  (Point
    (subtract
      (& (multiply yy-plus xy-pairs m))
      (& (multiply yz-pairs bxz3 m))
      m)
    (add
      (& (multiply yy-plus yy-minus m))
      (& (multiply xx3-minus-zz3 bxz3 m))
      m)
    (add
      (& (multiply yy-minus yz-pairs m))
      (& (multiply xy-pairs xx3-minus-zz3 m))
      m)))

;: `2 a b mod m`.
(define (multiply-twice
  [a : (& Residue)]
  [b : (& Residue)]
  [modulus : (& Modulus)]) : Residue
  (let
    [product (multiply a b modulus)]
    (add (& product) (& product) modulus)))

;: Complete doubling (RCB 2016, Algorithm 6 for a = -3).
(define (point-double [a : (& Point)] [curve : (& Curve)]) : Point
  (let
    [m (& curve.field)]
    [xx (multiply (& a.x) (& a.x) m)]
    [yy (multiply (& a.y) (& a.y) m)]
    [zz (multiply (& a.z) (& a.z) m)]
    [xy2 (multiply-twice (& a.x) (& a.y) m)]
    [xz2 (multiply-twice (& a.x) (& a.z) m)]
    [yz2 (multiply-twice (& a.y) (& a.z) m)]
    [zz3 (triple (& zz) m)]
    [bzz3
      (triple (& (subtract (& (multiply (& curve.b) (& zz) m)) (& xz2) m)) m)]
    [bxz6
      (triple
        (&
          (subtract
            (& (multiply (& curve.b) (& xz2) m))
            (& (add (& zz3) (& xx) m))
            m))
        m)]
    [yy-minus (subtract (& yy) (& bzz3) m)]
    [yy-plus (add (& yy) (& bzz3) m)]
    [xx3-minus-zz3 (subtract (& (triple (& xx) m)) (& zz3) m)]
    [yz2-yy2 (multiply-twice (& yz2) (& yy) m)]
    (Point
      (subtract
        (& (multiply (& yy-minus) (& xy2) m))
        (& (multiply (& bxz6) (& yz2) m))
        m)
      (add
        (& (multiply (& yy-plus) (& yy-minus) m))
        (& (multiply (& xx3-minus-zz3) (& bxz6) m))
        m)
      (add (& yz2-yy2) (& yz2-yy2) m))))

;: The affine form of a point that is not the identity.
(define (point-to-public [a : (& Point)] [curve : (& Curve)]) : PublicPointResult
  (match (invert (& a.z) (& curve.field))
    [(ResidueErr _) (PublicPointErr (CurveError (Infinity) 0))]
    [(ResidueOk z-inverse)
      (PublicPointOk
        (PublicPoint
          (multiply (& a.x) (& z-inverse) (& curve.field))
          (multiply (& a.y) (& z-inverse) (& curve.field))))]))

;: `[u]G + [v]Q` for PUBLIC scalars modulo n, as ECDSA verification needs:
;: variable time, one shared doubling chain (Shamir's trick).
(define (public-double-mul
  [u : (& Residue)]
  [v : (& Residue)]
  [q : (& Point)]
  [curve : (& Curve)]) : Point
  (let
    [u-bits : (Array u32 12) (from-montgomery u (& curve.order))]
    [v-bits : (Array u32 12) (from-montgomery v (& curve.order))]
    [g (point-from-public (& (generator curve)) curve)]
    [g-plus-q (point-add (& g) q curve)]
    [result (point-identity curve)]
    [bit : i64 (- (* 32 curve.order.count) 1)]
    (while (>= bit 0)
      (let
        [u-set : bool (limbs-bit? (& u-bits) bit)]
        [v-set : bool (limbs-bit? (& v-bits) bit)]
        (set! result (point-double (& result) curve))
        (cond
          [(and u-set v-set)
            (set! result (point-add (& result) (& g-plus-q) curve))]
          [u-set (set! result (point-add (& result) (& g) curve))]
          [v-set (set! result (point-add (& result) q curve))]
          [else unit])
        (set! bit (- bit 1))))
    result))

;; --- SEC1 uncompressed public points -----------------------------------------
;: Whether (x, y) satisfies y^2 = x^3 - 3x + b.
(define (on-curve? [x : (& Residue)] [y : (& Residue)] [curve : (& Curve)]) : bool
  (let
    [m (& curve.field)]
    [left (multiply y y m)]
    [cube (multiply (& (multiply x x m)) x m)]
    [right (add (& (subtract (& cube) (& (triple x m)) m)) (& curve.b) m)]
    (= (limbs-compare (& left.limbs) (& right.limbs)) 0)))

;: A validated public point from exactly the bytes `0x04 || X || Y`.
(define (public-point-parse [bytes : (& bytes)] [curve : (& Curve)]) : PublicPointResult
  (let
    [width : i64 (* 4 curve.field.count)]
    [size : i64 (byte_buf.bytes-length bytes)]
    (when
      (!= size (+ 1 (* 2 width)))
      (return (PublicPointErr (CurveError (InvalidLength) size))))
    (when
      (!= (byte_buf.bytes-ref bytes 0) (cast 4 : u8))
      (return (PublicPointErr (CurveError (InvalidPrefix) 0))))
    (match (residue-from-bytes bytes 1 (& curve.field))
      [(ResidueErr error) (PublicPointErr error)]
      [(ResidueOk x)
        (match (residue-from-bytes bytes (+ 1 width) (& curve.field))
          [(ResidueErr error) (PublicPointErr error)]
          [(ResidueOk y)
            (if (on-curve? (& x) (& y) curve)
              (PublicPointOk (PublicPoint x y))
              (PublicPointErr (CurveError (NotOnCurve) 0)))])])))

;: The SEC1 uncompressed encoding `0x04 || X || Y`.
(define (public-point-to-bytes [a : (& PublicPoint)] [curve : (& Curve)]) : byte_buf.ByteBuf
  (push-residue
    (push-residue
      (byte_buf.push
        (byte_buf.with-capacity (+ 1 (* 8 curve.field.count)))
        (cast 4 : u8))
      (& a.x)
      (& curve.field))
    (& a.y)
    (& curve.field)))