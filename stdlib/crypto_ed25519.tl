;# Strict pure Ed25519 public-key validation and signature verification
;# (RFC 8032 section 5.1.7) under the named policy `strict-v1`.
;#
;# strict-v1 accepts exactly when: the key and R are canonical 32-byte
;# encodings (y < p, no negative zero, on the curve); the key is not the
;# identity and lies in the prime-order subgroup; R lies in the prime-order
;# subgroup (the identity is allowed); S < L; and the uncofactored equation
;# [S]B = R + [k]A holds with k = SHA-512(R || A || M) mod L over the exact
;# encodings and message. There is no cofactored or ZIP-215 fallback.
;#
;# Public inputs only: point decoding, subgroup checks and verification use
;# variable-time double-and-add over public scalars, with a fixed number of
;# steps and no allocation. The scalar core (`scalar-reduce-wide!`,
;# `scalar-mul-add!`, `scalar-canonical-mask`) is fixed-work, branch-free on
;# its data and runs in caller-owned words, so a signer can reuse it on
;# secret storage. See docs/ed25519.md.
;#
;# Usage: `(import stdlib.crypto_ed25519 as ed25519)`
(import stdlib.byte_buf)
(import stdlib.crypto_curve25519_field as fe)
(import stdlib.crypto_secret as secret)
(import stdlib.crypto_sha512 as sha)
(import stdlib.iterator)
(cfg test (import stdlib.test))

;: A key that passed strict-v1 validation. Obtain it from `public-key-parse`.
(defstruct Ed25519PublicKey
  (octets (Array u8 32) (:opaque)))

;: Why a received public key failed strict-v1 validation.
(defenum Ed25519KeyError
  (Ed25519KeyWrongLength)
  (Ed25519KeyNonCanonical)
  (Ed25519KeyIdentity)
  (Ed25519KeyNotPrimeOrder))

;: A validated key or the stable rejection category.
(defenum Ed25519KeyResult
  (Ed25519KeyOk Ed25519PublicKey)
  (Ed25519KeyErr Ed25519KeyError))

;: Why a signature failed strict-v1 verification, in check order.
(defenum Ed25519Rejection
  (Ed25519SignatureWrongLength)
  (Ed25519ScalarNotReduced)
  (Ed25519NonCanonicalR)
  (Ed25519RNotPrimeOrder)
  (Ed25519EquationMismatch))

;: Valid, invalid with a public category, or a hashing failure. Anything but
;: `Ed25519Valid` must never be treated as an authenticated message.
(defenum Ed25519VerifyResult
  (Ed25519Valid)
  (Ed25519Invalid Ed25519Rejection)
  (Ed25519HashFailure sha.Sha512Error))

;: Words of caller-owned scratch the scalar core uses.
(define (scalar-work-words) : i64
  48)

;: 32 little-endian bytes from four little-endian 64-bit words.
(define (le-bytes [w0 : u64] [w1 : u64] [w2 : u64] [w3 : u64]) : (Array u8 32)
  (let
    [out : (Array u8 32) (make-array u8 32)]
    [words : (Array u64 4) (array w0 w1 w2 w3)]
    (for [i (iterator.range 0 32)]
      (set!
        (array-ref out i)
        (cast (shr (array-ref words (/ i 8)) (cast (* 8 (% i 8)) : u64)) : u8)))
    out))

;: The group order L = 2^252 + 27742317777372353535851937790883648493.
(define (order-bytes) : (Array u8 32)
  (le-bytes
    (cast 0x5812631a5cf5d3ed : u64)
    (cast 0x14def9dea2f79cd6 : u64)
    (cast 0 : u64)
    (cast 0x1000000000000000 : u64)))

;: The curve constant d = -121665/121666.
(define (d-bytes) : (Array u8 32)
  (le-bytes
    (cast 0x75eb4dca135978a3 : u64)
    (cast 0x00700a4d4141d8ab : u64)
    (cast 0x8cc740797779e898 : u64)
    (cast 0x52036cee2b6ffe73 : u64)))

;: 2d, the addition-formula constant.
(define (d2-bytes) : (Array u8 32)
  (le-bytes
    (cast 0xebd69b9426b2f159 : u64)
    (cast 0x00e0149a8283b156 : u64)
    (cast 0x198e80f2eef3d130 : u64)
    (cast 0x2406d9dc56dffce7 : u64)))

;: The base point's x coordinate (the even root for y = 4/5).
(define (base-x-bytes) : (Array u8 32)
  (le-bytes
    (cast 0xc9562d608f25d51a : u64)
    (cast 0x692cc7609525a7b2 : u64)
    (cast 0xc0a4e231fdd6dc5c : u64)
    (cast 0x216936d3cd6e53fe : u64)))

;: The base point's y coordinate, 4/5.
(define (base-y-bytes) : (Array u8 32)
  (le-bytes
    (cast 0x6666666666666658 : u64)
    (cast 0x6666666666666666 : u64)
    (cast 0x6666666666666666 : u64)
    (cast 0x6666666666666666 : u64)))

;: The base point's extended coordinate t = x y.
(define (base-t-bytes) : (Array u8 32)
  (le-bytes
    (cast 0x6dde8ab3a5b7dda3 : u64)
    (cast 0x20f09f80775152f5 : u64)
    (cast 0x66ea4e8e64abe37d : u64)
    (cast 0x67875f0fd78b7665 : u64)))

;: The encoding of the field element one, also the identity point.
(define (one-bytes) : (Array u8 32)
  (le-bytes (cast 1 : u64) (cast 0 : u64) (cast 0 : u64) (cast 0 : u64)))

;: Low 32 bits.
(define (low-word [value : u64]) : u64
  (bit-and value (cast 0xffffffff : u64)))

;: Little-endian 32-bit limb `index` (0..7) of L. The index is public.
(define (order-limb [index : i64]) : u64
  (cond
    [(= index 0) (cast 0x5cf5d3ed : u64)]
    [(= index 1) (cast 0x5812631a : u64)]
    [(= index 2) (cast 0xa2f79cd6 : u64)]
    [(= index 3) (cast 0x14def9de : u64)]
    [(= index 7) (cast 0x10000000 : u64)]
    [else (cast 0 : u64)]))

;: Little-endian 32-bit limb `index` of the bytes at `src`.
(unsafe
  (define (byte-limb [src : (Ptr u8)] [index : i64]) : u64
    (unsafe
      (let
        [word : u64 (cast 0 : u64)]
        (for [j (iterator.range 0 4)]
          (set!
            word
            (bit-or
              word
              (shl
                (cast (ptr-read (ptr-offset src (+ (* 4 index) j))) : u64)
                (cast (* 8 j) : u64)))))
        word))))

;: The remainder modulo L of the (32 * count)-bit little-endian limb value at
;: `wide`, written as 32 canonical bytes. `rem` is 16 words of scratch,
;: disjoint from `wide` and `dst`. Fixed work: per input bit, one shift and
;: one masked trial subtraction. Invariant: r < L, so 2r + bit < 2^254.
(unsafe
  (define (reduce-limbs!
    [dst : (MutPtr u8)]
    [wide : (Ptr u64)]
    [count : i64]
    [rem : (MutPtr u64)]) : unit
    (unsafe
      (for [j (iterator.range 0 16)]
        (ptr-write! (ptr-offset rem j) (cast 0 : u64)))
      (for [step (iterator.range 0 (* 32 count))]
        (let
          [index : i64 (- (- (* 32 count) 1) step)]
          [carry : u64
            (bit-and
              (shr
                (ptr-read (ptr-offset wide (/ index 32)))
                (cast (% index 32) : u64))
              (cast 1 : u64))]
          [borrow : u64 (cast 0 : u64)]
          (for [j (iterator.range 0 8)]
            (let
              [v : u64
                (bit-or
                  (shl (ptr-read (ptr-offset rem j)) (cast 1 : u64))
                  carry)]
              (ptr-write! (ptr-offset rem j) (low-word v))
              (set! carry (shr v (cast 32 : u64)))))
          ; Each step lies in [0, 2^33): bit 32 clear means a borrow.
          (for [j (iterator.range 0 8)]
            (let
              [v : u64
                (-
                  (-
                    (+ (ptr-read (ptr-offset rem j)) (cast 0x100000000 : u64))
                    (order-limb j))
                  borrow)]
              (ptr-write! (ptr-offset rem (+ 8 j)) (low-word v))
              (set! borrow (- (cast 1 : u64) (shr v (cast 32 : u64))))))
          ; A final borrow means 2r + bit < L, so keep it unreduced.
          (let
            [keep : u64 (secret.mask-u64 borrow)]
            (for [j (iterator.range 0 8)]
              (ptr-write!
                (ptr-offset rem j)
                (secret.select-u64
                  keep
                  (ptr-read (ptr-offset rem j))
                  (ptr-read (ptr-offset rem (+ 8 j)))))))))
      (for [i (iterator.range 0 32)]
        (ptr-write!
          (ptr-offset dst i)
          (cast
            (shr (ptr-read (ptr-offset rem (/ i 4))) (cast (* 8 (% i 4)) : u64))
            : u8))))))

;: Reduce the 64-byte little-endian value at `wide` (a SHA-512 digest) modulo
;: L into 32 canonical bytes at `dst`. Uses `work` words 0..31. `dst` may
;: alias `wide`; neither may overlap `work`. Fixed work.
(unsafe
  (define (scalar-reduce-wide!
    [dst : (MutPtr u8)]
    [wide : (Ptr u8)]
    [work : (MutPtr u64)]) : unit
    (unsafe
      (for [i (iterator.range 0 16)]
        (ptr-write! (ptr-offset work i) (byte-limb wide i)))
      (reduce-limbs! dst (ptr-cast work : (Ptr u64)) 16 (ptr-offset work 16)))))

;: dst = a * b + c mod L for 32-byte little-endian a, b and c (any values
;: below 2^256). Uses all `scalar-work-words` of `work`. `dst` may alias the
;: inputs; none may overlap `work`. Fixed work, no data-dependent branch or
;: index: each row step w + a_i * b_j + carry is at most 2^64 - 1, and the
;: full value is below 2^512.
(unsafe
  (define (scalar-mul-add!
    [dst : (MutPtr u8)]
    [a : (Ptr u8)]
    [b : (Ptr u8)]
    [c : (Ptr u8)]
    [work : (MutPtr u64)]) : unit
    (unsafe
      (for [i (iterator.range 0 8)]
        (ptr-write! (ptr-offset work (+ 32 i)) (byte-limb a i))
        (ptr-write! (ptr-offset work (+ 40 i)) (byte-limb b i))
        (ptr-write! (ptr-offset work i) (byte-limb c i))
        (ptr-write! (ptr-offset work (+ 8 i)) (cast 0 : u64)))
      (for [i (iterator.range 0 8)]
        (let
          [carry : u64 (cast 0 : u64)]
          (for [j (iterator.range 0 8)]
            (let
              [t : u64
                (+
                  (+
                    (ptr-read (ptr-offset work (+ i j)))
                    (*
                      (ptr-read (ptr-offset work (+ 32 i)))
                      (ptr-read (ptr-offset work (+ 40 j)))))
                  carry)]
              (ptr-write! (ptr-offset work (+ i j)) (low-word t))
              (set! carry (shr t (cast 32 : u64)))))
          (for [j (iterator.range (+ i 8) 16)]
            (let
              [t : u64 (+ (ptr-read (ptr-offset work j)) carry)]
              (ptr-write! (ptr-offset work j) (low-word t))
              (set! carry (shr t (cast 32 : u64)))))))
      (reduce-limbs! dst (ptr-cast work : (Ptr u64)) 16 (ptr-offset work 16)))))

;: All ones when the 32-byte little-endian value at `s` is below L, else
;: zero. Fixed work over all eight limbs.
(unsafe
  (define (scalar-canonical-mask [s : (Ptr u8)]) : u64
    (unsafe
      (let
        [borrow : u64 (cast 0 : u64)]
        (for [j (iterator.range 0 8)]
          (let
            [v : u64
              (-
                (- (+ (byte-limb s j) (cast 0x100000000 : u64)) (order-limb j))
                borrow)]
            (set! borrow (- (cast 1 : u64) (shr v (cast 32 : u64))))))
        (secret.mask-u64 borrow)))))

;: Public wrapper: a 64-byte value modulo L.
(define (scalar-reduce [wide : (Array u8 64)]) : (Array u8 32)
  (let
    [input : (Array u8 64) wide]
    [out : (Array u8 32) (make-array u8 32)]
    [work : (Array u64 48) (make-array u64 48)]
    (unsafe
      (scalar-reduce-wide!
        (ptr-cast (ptr-addr-of out) : (MutPtr u8))
        (ptr-cast (ptr-addr-of input) : (Ptr u8))
        (ptr-cast (ptr-addr-of work) : (MutPtr u64))))
    out))

;: Public wrapper: a * b + c modulo L.
(define (scalar-mul-add
  [a : (Array u8 32)]
  [b : (Array u8 32)]
  [c : (Array u8 32)]) : (Array u8 32)
  (let
    [x : (Array u8 32) a]
    [y : (Array u8 32) b]
    [z : (Array u8 32) c]
    [out : (Array u8 32) (make-array u8 32)]
    [work : (Array u64 48) (make-array u64 48)]
    (unsafe
      (scalar-mul-add!
        (ptr-cast (ptr-addr-of out) : (MutPtr u8))
        (ptr-cast (ptr-addr-of x) : (Ptr u8))
        (ptr-cast (ptr-addr-of y) : (Ptr u8))
        (ptr-cast (ptr-addr-of z) : (Ptr u8))
        (ptr-cast (ptr-addr-of work) : (MutPtr u64))))
    out))

;: True when the 32 little-endian bytes encode a value below L.
(define (scalar-canonical? [s : (Array u8 32)]) : bool
  (let
    [x : (Array u8 32) s]
    (!=
      (unsafe
        (scalar-canonical-mask (ptr-cast (ptr-addr-of x) : (Ptr u8))))
      (cast 0 : u64))))

;: Bit `index` (0 = least significant) of a public little-endian scalar.
(define (scalar-bit? [s : (& (Array u8 32))] [index : i64]) : bool
  (!=
    (bit-and
      (shr (array-ref s (/ index 8)) (cast (% index 8) : u8))
      (cast 1 : u8))
    (cast 0 : u8)))

;: Extended coordinates (X:Y:Z:T) with x = X/Z, y = Y/Z and xy = T/Z.
(defstruct EdPoint
  (x fe.Tight)
  (y fe.Tight)
  (z fe.Tight)
  (t fe.Tight))

;: One field callback's workspace, temporaries and constants 1, d and 2d.
(defstruct Curve
  (work fe.FieldWorkspace)
  (loose fe.Loose)
  (one fe.Tight)
  (d fe.Tight)
  (d2 fe.Tight)
  (t0 fe.Tight)
  (t1 fe.Tight)
  (t2 fe.Tight)
  (t3 fe.Tight)
  (t4 fe.Tight)
  (t5 fe.Tight))

;: The four handles starting at slot `first` of the wide workspace.
(define (slot-point [extra : (& (Array fe.Tight 24))] [first : i64]) : EdPoint
  (EdPoint
    (array-ref extra first)
    (array-ref extra (+ first 1))
    (array-ref extra (+ first 2))
    (array-ref extra (+ first 3))))

;: Load a canonical constant encoding into `dst`.
(unsafe
  (define (load-constant! [dst : fe.Tight] [value : (Array u8 32)]) : unit
    (let
      [bytes : (Array u8 32) value]
      (unsafe
        (fe.decode-canonical!
          dst
          (ptr-cast (ptr-addr-of bytes) : (Ptr (Array u8 32)))))
      unit)))

;: Points use wide slots 0..15; temporaries use slots 16..21.
(unsafe
  (define (curve-context
    [work : fe.FieldWorkspace]
    [extra : (& (Array fe.Tight 24))]) : Curve
    (let
      [curve : Curve
        (unsafe
          (Curve
            work
            (fe.loose-result work)
            (fe.left work)
            (fe.right work)
            (fe.result-slot work)
            (array-ref extra 16)
            (array-ref extra 17)
            (array-ref extra 18)
            (array-ref extra 19)
            (array-ref extra 20)
            (array-ref extra 21)))]
      (unsafe
        (load-constant! curve.one (one-bytes))
        (load-constant! curve.d (d-bytes))
        (load-constant! curve.d2 (d2-bytes)))
      curve)))

(unsafe
  (define (fadd! [c : Curve] [dst : fe.Tight] [a : fe.Tight] [b : fe.Tight]) : unit
    (unsafe
      (fe.add! c.loose a b)
      (fe.carry! dst c.loose))))

(unsafe
  (define (fsub! [c : Curve] [dst : fe.Tight] [a : fe.Tight] [b : fe.Tight]) : unit
    (unsafe
      (fe.subtract! c.loose a b)
      (fe.carry! dst c.loose))))

(unsafe
  (define (fneg! [c : Curve] [dst : fe.Tight] [a : fe.Tight]) : unit
    (unsafe
      (fe.negate! c.loose a)
      (fe.carry! dst c.loose))))

(unsafe
  (define (fmul! [c : Curve] [dst : fe.Tight] [a : fe.Tight] [b : fe.Tight]) : unit
    (unsafe
      (fe.multiply! dst a b c.work))))

(unsafe
  (define (point-set-identity! [c : Curve] [p : EdPoint]) : unit
    (unsafe
      (fe.zero! p.x)
      (fe.freeze! p.y c.one)
      (fe.freeze! p.z c.one)
      (fe.zero! p.t))))

;: -P: negate X and T.
(unsafe
  (define (point-negate! [c : Curve] [dst : EdPoint] [p : EdPoint]) : unit
    (unsafe
      (fneg! c dst.x p.x)
      (fe.freeze! dst.y p.y)
      (fe.freeze! dst.z p.z)
      (fneg! c dst.t p.t))))

;: r = p + q with the complete a = -1 formula add-2008-hwcd-3 (k = 2d).
;: `r` may coincide with `p` or `q`: every input is read before it is written.
(unsafe
  (define (point-add! [c : Curve] [r : EdPoint] [p : EdPoint] [q : EdPoint]) : unit
    (unsafe
      (fsub! c c.t0 p.y p.x)
      (fsub! c c.t1 q.y q.x)
      (fmul! c c.t0 c.t0 c.t1)
      (fadd! c c.t1 p.y p.x)
      (fadd! c c.t2 q.y q.x)
      (fmul! c c.t1 c.t1 c.t2)
      (fmul! c c.t2 p.t q.t)
      (fmul! c c.t2 c.t2 c.d2)
      (fmul! c c.t3 p.z q.z)
      (fadd! c c.t3 c.t3 c.t3)
      ; t0..t3 = A, B, C, D. Form E, F, G and H.
      (fsub! c c.t4 c.t1 c.t0)
      (fsub! c c.t5 c.t3 c.t2)
      (fadd! c c.t3 c.t3 c.t2)
      (fadd! c c.t1 c.t1 c.t0)
      (fmul! c r.x c.t4 c.t5)
      (fmul! c r.y c.t3 c.t1)
      (fmul! c r.t c.t4 c.t1)
      (fmul! c r.z c.t5 c.t3))))

;: r = 2p with dbl-2008-hwcd for a = -1. `r` may coincide with `p`.
(unsafe
  (define (point-double! [c : Curve] [r : EdPoint] [p : EdPoint]) : unit
    (unsafe
      (fmul! c c.t0 p.x p.x)
      (fmul! c c.t1 p.y p.y)
      (fmul! c c.t2 p.z p.z)
      (fadd! c c.t2 c.t2 c.t2)
      (fadd! c c.t3 p.x p.y)
      (fmul! c c.t3 c.t3 c.t3)
      (fsub! c c.t3 c.t3 c.t0)
      (fsub! c c.t3 c.t3 c.t1)
      ; t0..t3 = A, B, C, E. G = B - A, F = G - C, H = -(A + B).
      (fsub! c c.t4 c.t1 c.t0)
      (fsub! c c.t5 c.t4 c.t2)
      (fadd! c c.t0 c.t0 c.t1)
      (fneg! c c.t0 c.t0)
      (fmul! c r.x c.t3 c.t5)
      (fmul! c r.y c.t4 c.t0)
      (fmul! c r.t c.t3 c.t0)
      (fmul! c r.z c.t5 c.t4))))

;: All ones when `p` is the identity: X = 0 and Y = Z (Z is never zero).
(unsafe
  (define (point-identity-mask [c : Curve] [p : EdPoint]) : u64
    (unsafe
      (bit-and (fe.zero-mask p.x c.work) (fe.equal-mask p.y p.z c.work)))))

;: Decode a strict RFC 8032 encoding into `p`. Returns all ones on success;
;: otherwise zero and `p` holds unspecified field values. The sign bit is
;: removed before canonical y admission; x comes from the even square root
;: of (y^2 - 1) / (d y^2 + 1), negated when the sign is set; x = 0 with sign
;: one (negative zero) is rejected; the curve equation is checked last.
(unsafe
  (define (point-decode!
    [c : Curve]
    [p : EdPoint]
    [encoding : (& (Array u8 32))]) : u64
    (let
      [bytes : (Array u8 32) (make-array u8 32)]
      (for [i (iterator.range 0 32)]
        (set! (array-ref bytes i) (array-ref encoding i)))
      (let
        [sign : u64
          (secret.mask-u64
            (shr (cast (array-ref bytes 31) : u64) (cast 7 : u64)))]
        (set!
          (array-ref bytes 31)
          (bit-and (array-ref bytes 31) (cast 0x7f : u8)))
        (unsafe
          (let
            [ok : u64
              (fe.canonical-mask
                (fe.decode-canonical!
                  p.y
                  (ptr-cast (ptr-addr-of bytes) : (Ptr (Array u8 32)))))]
            (fmul! c c.t0 p.y p.y)
            (fsub! c c.t1 c.t0 c.one)
            (fmul! c c.t2 c.d c.t0)
            (fadd! c c.t2 c.t2 c.one)
            (set! ok (bit-and ok (fe.sqrt-ratio! p.x c.t1 c.t2 c.work)))
            (set!
              ok
              (bit-and ok (bit-not (bit-and sign (fe.zero-mask p.x c.work)))))
            (fneg! c c.t3 p.x)
            (fe.select! p.x sign c.t3 p.x)
            (fe.freeze! p.z c.one)
            (fmul! c p.t p.x p.y)
            ; -x^2 + y^2 = 1 + d x^2 y^2
            (fmul! c c.t0 p.x p.x)
            (fmul! c c.t1 p.y p.y)
            (fsub! c c.t2 c.t1 c.t0)
            (fmul! c c.t3 c.t0 c.t1)
            (fmul! c c.t3 c.t3 c.d)
            (fadd! c c.t3 c.t3 c.one)
            (bit-and ok (fe.equal-mask c.t2 c.t3 c.work))))))))

;: The canonical encoding of `p`: y with the parity of x in bit 255.
(unsafe
  (define (point-encode [c : Curve] [p : EdPoint]) : (Array u8 32)
    (let
      [out : (Array u8 32) (make-array u8 32)]
      (unsafe
        (fe.invert-or-zero! c.t0 p.z c.work)
        (fmul! c c.t1 p.x c.t0)
        (fmul! c c.t2 p.y c.t0)
        (fe.encode!
          (ptr-cast (ptr-addr-of out) : (MutPtr (Array u8 32)))
          c.t2
          c.work))
      (let
        [parity : u64
          (unsafe
            (fe.parity-mask c.t1 c.work))]
        (set!
          (array-ref out 31)
          (bit-or
            (array-ref out 31)
            (cast (bit-and parity (cast 0x80 : u64)) : u8))))
      out)))

;: r = [s]p by public double-and-add over all 256 bits. `r` must not
;: coincide with `p`.
(unsafe
  (define (point-mul-public!
    [c : Curve]
    [r : EdPoint]
    [p : EdPoint]
    [s : (& (Array u8 32))]) : unit
    (unsafe
      (point-set-identity! c r)
      (for [step (iterator.range 0 256)]
        (point-double! c r r)
        (when (scalar-bit? s (- 255 step)) (point-add! c r r p))))))

;: r = [s]p + [k]q by joint public double-and-add over 256 bits. `r` must
;: not coincide with `p` or `q`.
(unsafe
  (define (point-double-mul-public!
    [c : Curve]
    [r : EdPoint]
    [s : (& (Array u8 32))]
    [p : EdPoint]
    [k : (& (Array u8 32))]
    [q : EdPoint]) : unit
    (unsafe
      (point-set-identity! c r)
      (for [step (iterator.range 0 256)]
        (point-double! c r r)
        (when (scalar-bit? s (- 255 step)) (point-add! c r r p))
        (when (scalar-bit? k (- 255 step)) (point-add! c r r q))))))

;: True when [L]p is the identity. `scratch` must not coincide with `p`.
(unsafe
  (define (point-prime-order? [c : Curve] [scratch : EdPoint] [p : EdPoint]) : bool
    (let
      [order : (Array u8 32) (order-bytes)]
      (unsafe
        (point-mul-public! c scratch p (& order))
        (!= (point-identity-mask c scratch) (cast 0 : u64))))))

;: Internal outcome codes shared by the field callbacks.
(define (code-valid) : i64
  0)

;: strict-v1 key checks on decoded slots: 0 or a positive key-error code.
(unsafe
  (define (key-code
    [c : Curve]
    [a : EdPoint]
    [scratch : EdPoint]
    [encoding : (& (Array u8 32))]) : i64
    (unsafe
      (cond
        [(= (point-decode! c a encoding) (cast 0 : u64)) 1]
        [(!= (point-identity-mask c a) (cast 0 : u64)) 2]
        [(not (point-prime-order? c scratch a)) 3]
        [else (code-valid)]))))

;: The public key category for a nonzero `key-code` result.
(define (key-error [code : i64]) : Ed25519KeyError
  (cond
    [(= code 1) (Ed25519KeyNonCanonical)]
    [(= code 2) (Ed25519KeyIdentity)]
    [else (Ed25519KeyNotPrimeOrder)]))

;: Inputs of one field callback; `outcome` is unused on input. Opaque so
;: only this module builds jobs.
(defstruct CurveJob
  (key (Array u8 32) (:opaque))
  (r (Array u8 32) (:opaque))
  (s (Array u8 32) (:opaque))
  (k (Array u8 32) (:opaque))
  (outcome i64 (:opaque)))

;: A job serialized for a field callback: key at bytes 0..31, R at 32..63,
;: S at 64..95, k at 96..127 and the outcome code at byte 128.
(define (job-buffer [job : CurveJob]) : (Array u8 129)
  (let
    [out : (Array u8 129) (make-array u8 129)]
    (for [i (iterator.range 0 32)]
      (set! (array-ref out i) (array-ref job.key i))
      (set! (array-ref out (+ 32 i)) (array-ref job.r i))
      (set! (array-ref out (+ 64 i)) (array-ref job.s i))
      (set! (array-ref out (+ 96 i)) (array-ref job.k i)))
    (set! (array-ref out 128) (cast 255 : u8))
    out))

;: The 32-byte job field at `offset`.
(define (job-field [job : (& bytes)] [offset : i64]) : (Array u8 32)
  (let
    [out : (Array u8 32) (make-array u8 32)]
    (for [i (iterator.range 0 32)]
      (set! (array-ref out i) (byte_buf.bytes-ref job (+ offset i))))
    out))

;: Field callback for `public-key-parse`.
(define (key-callback
  [work : fe.FieldWorkspace]
  [extra : (& slots (Array fe.Tight 24))]
  [job : (&mut job bytes)]) : unit
  (let
    [key : (Array u8 32) (job-field job 0)]
    [code : i64
      (unsafe
        (key-code
          (curve-context work extra)
          (slot-point extra 0)
          (slot-point extra 4)
          (& key)))]
    (byte_buf.bytes-set! job 128 (cast code : u8))))

;: Field callback for `verify`.
(define (equation-callback
  [work : fe.FieldWorkspace]
  [extra : (& slots (Array fe.Tight 24))]
  [job : (&mut job bytes)]) : unit
  (let
    [input : CurveJob
      (CurveJob
        (job-field job 0)
        (job-field job 32)
        (job-field job 64)
        (job-field job 96)
        -1)]
    [code : i64
      (unsafe
        (equation-code (curve-context work extra) extra (& input)))]
    (byte_buf.bytes-set! job 128 (cast code : u8))))

;: Validate a received public key under strict-v1: exactly 32 bytes, a
;: canonical on-curve encoding, not the identity, and [L]A = identity.
(define (public-key-parse [encoding : (& bytes)]) : Ed25519KeyResult
  (if (!= (byte_buf.bytes-length encoding) 32)
    (Ed25519KeyErr (Ed25519KeyWrongLength))
    (let
      [job : CurveJob
        (CurveJob
          (make-array u8 32)
          (make-array u8 32)
          (make-array u8 32)
          (make-array u8 32)
          -1)]
      (for [i (iterator.range 0 32)]
        (set! (array-ref job.key i) (byte_buf.bytes-ref encoding i)))
      (let
        [buffer : (Array u8 129) (job-buffer job)]
        [_ : unit
          (unsafe
            (fe.with-public-field-wide!
              (__tl_bytes-mut-view buffer 0 129)
              key-callback))]
        [code : i64 (cast (array-ref buffer 128) : i64)]
        (if (= code (code-valid))
          (Ed25519KeyOk (Ed25519PublicKey job.key))
          (Ed25519KeyErr (key-error code)))))))

;: The validated key's 32 canonical bytes.
(define (public-key-bytes [key : (& Ed25519PublicKey)]) : (Array u8 32)
  key.octets)

;: Rejection codes after the key: 4 noncanonical R, 5 R outside the prime
;: subgroup, 6 equation mismatch. `job.key` must already satisfy strict-v1.
;: [L]R runs only after a mismatch: A and B have prime order, so a match
;: puts R in their subgroup and [L]R would be the identity.
(unsafe
  (define (equation-code
    [c : Curve]
    [extra : (& (Array fe.Tight 24))]
    [job : (& CurveJob)]) : i64
    (unsafe
      (let
        [acc : EdPoint (slot-point extra 0)]
        [r : EdPoint (slot-point extra 4)]
        [base : EdPoint (slot-point extra 8)]
        [minus-a : EdPoint (slot-point extra 12)]
        (cond
          [(= (point-decode! c r (& job.r)) (cast 0 : u64)) 4]
          [(= (point-decode! c minus-a (& job.key)) (cast 0 : u64)) 1]
          [else
            (point-negate! c minus-a minus-a)
            (load-constant! base.x (base-x-bytes))
            (load-constant! base.y (base-y-bytes))
            (fe.freeze! base.z c.one)
            (load-constant! base.t (base-t-bytes))
            (point-double-mul-public! c acc (& job.s) base (& job.k) minus-a)
            (let
              [encoded : (Array u8 32) (point-encode c acc)]
              [diff : u8 (cast 0 : u8)]
              (for [i (iterator.range 0 32)]
                (set!
                  diff
                  (bit-or
                    diff
                    (bit-xor (array-ref encoded i) (array-ref job.r i)))))
              (cond
                [(= diff (cast 0 : u8)) (code-valid)]
                [(not (point-prime-order? c acc r)) 5]
                [else 6]))])))))

;: The public rejection category for an `equation-code` result.
(define (rejection [code : i64]) : Ed25519Rejection
  (cond
    [(= code 4) (Ed25519NonCanonicalR)]
    [(= code 5) (Ed25519RNotPrimeOrder)]
    [else (Ed25519EquationMismatch)]))

;: Verify a 64-byte `R || S` signature over the exact message bytes under
;: strict-v1. The length and S < L are checked before hashing; SHA-512 runs
;: once over R, the key and the message; then R is decoded, [S]B = R + [k]A
;: is tested without a cofactor, and on a mismatch [L]R picks the category.
(define (verify
  [key : Ed25519PublicKey]
  [message : (& message bytes)]
  [signature : (& signature bytes)]) : Ed25519VerifyResult
  (if (!= (byte_buf.bytes-length signature) 64)
    (Ed25519Invalid (Ed25519SignatureWrongLength))
    (let
      [job : CurveJob
        (CurveJob
          key.octets
          (make-array u8 32)
          (make-array u8 32)
          (make-array u8 32)
          -1)]
      (for [i (iterator.range 0 32)]
        (set! (array-ref job.r i) (byte_buf.bytes-ref signature i))
        (set! (array-ref job.s i) (byte_buf.bytes-ref signature (+ 32 i))))
      (if (not (scalar-canonical? job.s))
        (Ed25519Invalid (Ed25519ScalarNotReduced))
        (let
          [state : sha.Sha512State (sha.new)]
          (sha.update! (&mut state) (__tl_bytes-view job.r 0 32))
          (sha.update! (&mut state) (__tl_bytes-view job.key 0 32))
          (match (sha.update! (&mut state) message)
            [(Sha512UpdateErr error) (Ed25519HashFailure error)]
            [(Sha512UpdateOk)
              (match (sha.finalize! (&mut state))
                [(Sha512FinalizeErr error) (Ed25519HashFailure error)]
                [(Sha512FinalizeOk digest)
                  (set! job.k (scalar-reduce (sha.digest-bytes (& digest))))
                  (let
                    [buffer : (Array u8 129) (job-buffer job)]
                    [_ : unit
                      (unsafe
                        (fe.with-public-field-wide!
                          (__tl_bytes-mut-view buffer 0 129)
                          equation-callback))]
                    [code : i64 (cast (array-ref buffer 128) : i64)]
                    (if (= code (code-valid))
                      (Ed25519Valid)
                      (Ed25519Invalid (rejection code))))])]))))))