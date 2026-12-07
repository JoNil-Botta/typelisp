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
;# its data and runs in caller-owned words, so the signer reuses it on
;# secret storage.
;#
;# Signing (RFC 8032 sections 5.1.5-5.1.6): `signer-from-seed` consumes an
;# exact 32-byte seed and `signer-from-openssh` OpenSSH's `seed || public`
;# value; `sign` returns `R || S` only after `verify` accepts it. Secret
;# work runs in cleanup-owned storage with a fixed schedule and masked table
;# selection. See docs/ed25519.md.
;#
;# Usage: `(import stdlib.crypto_ed25519 as ed25519)`
(import stdlib.byte_buf)
(import stdlib.crypto_curve25519_field as fe)
(import stdlib.crypto_secret as secret)
(import stdlib.crypto_sha512 as sha)
(import stdlib.crypto_stack_scrub as scrub)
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
  (:must-use)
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
  (:must-use)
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

;: The base point B in extended coordinates with Z = 1.
(unsafe
  (define (load-base! [c : Curve] [base : EdPoint]) : unit
    (unsafe
      (load-constant! base.x (base-x-bytes))
      (load-constant! base.y (base-y-bytes))
      (fe.freeze! base.z c.one)
      (load-constant! base.t (base-t-bytes)))))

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
            (load-base! c base)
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
          [hashed : sha.Sha512UpdateResult
            (match (sha.update! (&mut state) (__tl_bytes-view job.r 0 32))
              [(Sha512UpdateErr error) (sha.Sha512UpdateErr error)]
              [(Sha512UpdateOk)
                (match (sha.update! (&mut state) (__tl_bytes-view job.key 0 32))
                  [(Sha512UpdateErr error) (sha.Sha512UpdateErr error)]
                  [(Sha512UpdateOk) (sha.update! (&mut state) message)])])]
          (match hashed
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

;; Pure Ed25519 signing (RFC 8032 sections 5.1.5 and 5.1.6) from an exact
;; 32-byte seed. Secret work runs in cleanup-owned storage; see the signing
;; section of docs/ed25519.md for the layout and the fault policy.
;: A live signer: the clamped scalar s (bytes 0..31) and nonce prefix
;: (bytes 32..63) of SHA-512(seed), and A = [s]B. Move-only; closing wipes
;: the expanded key. A pairwise-verification fault closes it early.
(defstruct Ed25519Signer
  (:cleanup close-signer)
  (expanded secret.SecretNominal (:owned) (:opaque))
  (public (Array u8 32) (:opaque)))

;: Why no signer was constructed. Carries no secret byte.
(defenum Ed25519SignerError
  (Ed25519PrivateWrongLength i64)
  (Ed25519SignerStorage secret.SecretError)
  (Ed25519SignerHash sha.Sha512Error)
  (Ed25519InvalidKeyPair))

;: Owns the new signer on success.
(defenum Ed25519SignerResult
  (:cleanup close-signer-result)
  (:must-use)
  (Ed25519SignerOk Ed25519Signer (:owned))
  (Ed25519SignerErr Ed25519SignerError))

;: Why no signature was released. After `Ed25519SignFault` the signer is
;: closed and every later call returns `Ed25519SignerUnusable`.
(defenum Ed25519SignError
  (Ed25519SignerUnusable)
  (Ed25519SignStorage secret.SecretError)
  (Ed25519SignHash sha.Sha512Error)
  (Ed25519SignFault))

;: The 64-byte `R || S` signature, or why none was released.
(defenum Ed25519SignResult
  (:must-use)
  (Ed25519Signed (Array u8 64))
  (Ed25519SignErr Ed25519SignError))

;; Signing scratch payload, after the field area. The kernel uses the
;; first 2240 bytes: the [0]B..[15]B table (16 entries of X, Y, Z and T
;; encodings), the selected entry, the scalar and the encoded result.
;: Bytes of one table entry: X, Y, Z and T encodings.
(define (table-entry-bytes) : i64
  128)

;: Payload offset of the selected table entry.
(define (picked-offset) : i64
  2048)

;: Payload offset of the kernel's 32-byte input scalar.
(define (scalar-offset) : i64
  2176)

;: Payload offset of the kernel's encoded output point.
(define (point-offset) : i64
  2208)

;: Payload bytes the fixed-base kernel uses.
(define (kernel-payload) : i64
  2240)

;: Payload offset of the 64-byte SHA-512 digest.
(define (digest-offset) : i64
  2240)

;: Payload offset of k = SHA-512(R || A || M) mod L.
(define (challenge-offset) : i64
  2304)

;: Payload offset of S = r + k s mod L.
(define (response-offset) : i64
  2336)

;: Payload offset of the scalar core's scratch words.
(define (work-offset) : i64
  2368)

;: Bytes of one signing scratch owner: field area, kernel payload, digest,
;: k, S and the scalar core's words.
(define (scratch-bytes) : i64
  (+ (fe.secret-wide-bytes) (+ (work-offset) (* 8 (scalar-work-words)))))

;: Encode the four coordinates of `p` at `dst`.
(unsafe
  (define (store-entry! [c : Curve] [dst : (MutPtr u8)] [p : EdPoint]) : unit
    (unsafe
      (fe.encode! (ptr-cast dst : (MutPtr (Array u8 32))) p.x c.work)
      (fe.encode!
        (ptr-cast (ptr-offset dst 32) : (MutPtr (Array u8 32)))
        p.y
        c.work)
      (fe.encode!
        (ptr-cast (ptr-offset dst 64) : (MutPtr (Array u8 32)))
        p.z
        c.work)
      (fe.encode!
        (ptr-cast (ptr-offset dst 96) : (MutPtr (Array u8 32)))
        p.t
        c.work))))

;: Decode four canonical coordinate encodings at `src` into `p`.
(unsafe
  (define (load-entry! [p : EdPoint] [src : (MutPtr u8)]) : unit
    (unsafe
      (fe.decode-rfc7748! p.x (ptr-cast src : (Ptr (Array u8 32))))
      (fe.decode-rfc7748!
        p.y
        (ptr-cast (ptr-offset src 32) : (Ptr (Array u8 32))))
      (fe.decode-rfc7748!
        p.z
        (ptr-cast (ptr-offset src 64) : (Ptr (Array u8 32))))
      (fe.decode-rfc7748!
        p.t
        (ptr-cast (ptr-offset src 96) : (Ptr (Array u8 32))))
      unit)))

;: Copy table entry `index` (a secret value below 16) to the picked slot.
;: Every entry is read in full and combined through a mask, so neither an
;: address nor a branch depends on `index`.
(unsafe
  (define (table-select! [payload : (MutPtr u8)] [index : u64]) : unit
    (unsafe
      (let
        [table (ptr-cast payload : (Ptr u64))]
        [picked (ptr-cast (ptr-offset payload (picked-offset)) : (MutPtr u64))]
        (for [w (iterator.range 0 16)]
          (ptr-write! (ptr-offset picked w) (cast 0 : u64)))
        (for [j (iterator.range 0 16)]
          (let
            [mask : u64
              (bit-not (secret.nonzero-mask-u64 (bit-xor index (cast j : u64))))]
            (for [w (iterator.range 0 16)]
              (ptr-write!
                (ptr-offset picked w)
                (bit-or
                  (ptr-read (ptr-offset picked w))
                  (bit-and mask (ptr-read (ptr-offset table (+ (* 16 j) w)))))))))))))

;: Four-bit window `window` (0 = least significant) of the scalar.
(unsafe
  (define (scalar-window [payload : (MutPtr u8)] [window : i64]) : u64
    (unsafe
      (bit-and
        (shr
          (cast
            (ptr-read (ptr-offset payload (+ (scalar-offset) (shr window 1))))
            : u64)
          (cast (* 4 (bit-and window 1)) : u64))
        (cast 15 : u64)))))

;: Secret field callback: the encoding of [n]B for the 32-byte scalar n at
;: the scalar offset, written at the point offset. Fixed work: the table
;: [0]B..[15]B is rebuilt, then 64 windows from the top each take four
;: doublings, one full-table masked select and one complete addition.
(unsafe
  (define (fixed-base-callback
    [work : fe.FieldWorkspace]
    [extra : (& slots (Array fe.Tight 24))]
    [payload : (MutPtr u8)]) : unit
    (unsafe
      (let
        [c : Curve (curve-context work extra)]
        [acc : EdPoint (slot-point extra 0)]
        [base : EdPoint (slot-point extra 4)]
        [picked : EdPoint (slot-point extra 8)]
        (load-base! c base)
        (point-set-identity! c acc)
        (for [j (iterator.range 0 16)]
          (store-entry! c (ptr-offset payload (* j (table-entry-bytes))) acc)
          (point-add! c acc acc base))
        (point-set-identity! c acc)
        (for [step (iterator.range 0 64)]
          (point-double! c acc acc)
          (point-double! c acc acc)
          (point-double! c acc acc)
          (point-double! c acc acc)
          (table-select! payload (scalar-window payload (- 63 step)))
          (load-entry! picked (ptr-offset payload (picked-offset)))
          (point-add! c acc acc picked))
        (let
          [encoded : (Array u8 32) (point-encode c acc)]
          (for [i (iterator.range 0 32)]
            (ptr-write!
              (ptr-offset payload (+ (point-offset) i))
              (array-ref encoded i))))))))

;: A zeroed signing scratch owner with every byte published.
(define (scratch-new) : secret.SecretBytesResult
  (match (secret.bytes-new (scratch-bytes))
    [(SecretBytesErr error) (secret.SecretBytesErr error)]
    [(SecretBytesOk owned)
      (match (unsafe
        (secret.bytes-set-length! (&mut owned) (scratch-bytes)))
        [(SecretErr error)
          (secret.close-bytes owned)
          (secret.SecretBytesErr error)]
        [(SecretOk) (secret.SecretBytesOk owned)])]))

;: SHA-512(first || second || message) mod L into the payload at `dst`.
;: `first` is 32 bytes of secret or unpublished storage, `second` 32 public
;: bytes or null for none. The state is wiped on every outcome, and the
;: retired SHA-512 and reduction frames are scrubbed before returning.
(unsafe
  (define (hash-scalar!
    [payload : (MutPtr u8)]
    [first : (Ptr u8)]
    [second : (Ptr u8)]
    [message : (& bytes)]
    [dst : i64]) : sha.Sha512UpdateResult
    (let
      [state : sha.Sha512State (sha.new)]
      [extra : i64
        (if (ptr-null? second)
          0
          32)]
      [status : sha.Sha512UpdateResult
        (match (unsafe
          (sha.update-from-pointer! (&mut state) first 32))
          [(Sha512UpdateErr error) (sha.Sha512UpdateErr error)]
          [(Sha512UpdateOk)
            (match (unsafe
              (sha.update-from-pointer! (&mut state) second extra))
              [(Sha512UpdateErr error) (sha.Sha512UpdateErr error)]
              [(Sha512UpdateOk) (sha.update! (&mut state) message)])])]
      [result : sha.Sha512UpdateResult
        (match status
          [(Sha512UpdateErr error)
            (sha.wipe-state! (&mut state))
            (sha.Sha512UpdateErr error)]
          [(Sha512UpdateOk)
            (match (unsafe
              (sha.consume-finalize-into!
                (&mut state)
                (ptr-offset payload (digest-offset))
                64))
              [(Sha512FinalizeIntoErr error) (sha.Sha512UpdateErr error)]
              [(Sha512FinalizeIntoOk)
                (unsafe
                  (scalar-reduce-wide!
                    (ptr-offset payload dst)
                    (ptr-cast (ptr-offset payload (digest-offset)) : (Ptr u8))
                    (ptr-cast (ptr-offset payload (work-offset)) : (MutPtr u64))))
                (sha.Sha512UpdateOk)])])]
      (scrub.tree!)
      result)))

;: Encoding of [n]B for the 32 secret bytes already at the payload's scalar
;: offset, through the scratch owner whose payload starts at `payload`.
(defenum PointResult
  (:must-use)
  (PointOk (Array u8 32))
  (PointErr secret.SecretError))

(unsafe
  (define (fixed-base!
    [scratch : (&mut secret.SecretBytes)]
    [payload : (MutPtr u8)]) : PointResult
    (match (unsafe
      (fe.with-secret-field-wide!
        scratch
        (kernel-payload)
        (lambda ([work : fe.FieldWorkspace]
          [extra : (& slots (Array fe.Tight 24))]
          [payload : (MutPtr u8)]) : unit
          (unsafe
            (fixed-base-callback work extra payload)))))
      [(SecretErr error) (PointErr error)]
      [(SecretOk)
        (let
          [out : (Array u8 32) (make-array u8 32)]
          (for [i (iterator.range 0 32)]
            (set!
              (array-ref out i)
              (unsafe
                (ptr-read (ptr-offset payload (+ (point-offset) i))))))
          (PointOk out))])))

;: Hash the 32 seed bytes at `seed` once, clamp the lower half as s, keep
;: the upper half as the prefix and derive A = [s]B. The expanded key moves
;: into the signer; every failure wipes it. The retired SHA-512 and
;: fixed-base frames are scrubbed before returning.
(unsafe
  (define (expand-seed [seed : (Ptr u8)]) : Ed25519SignerResult
    (let
      [expanded : secret.SecretFixed (secret.fixed-zero (secret.Secret64))]
      [result : Ed25519SignerResult
        (match (unsafe
          (secret.fixed-write-pointer (&mut expanded) 0 64))
          [(SecretWriteErr error)
            (secret.close-fixed expanded)
            (Ed25519SignerErr (Ed25519SignerStorage error))]
          [(SecretWriteOk key)
            (let
              [state : sha.Sha512State (sha.new)]
              [hashed : sha.Sha512FinalizeIntoResult
                (match (unsafe
                  (sha.update-from-pointer! (&mut state) seed 32))
                  [(Sha512UpdateErr error)
                    (sha.wipe-state! (&mut state))
                    (sha.Sha512FinalizeIntoErr error)]
                  [(Sha512UpdateOk)
                    (unsafe
                      (sha.consume-finalize-into! (&mut state) key 64))])]
              (match hashed
                [(Sha512FinalizeIntoErr error)
                  (secret.close-fixed expanded)
                  (Ed25519SignerErr (Ed25519SignerHash error))]
                [(Sha512FinalizeIntoOk)
                  (unsafe
                    (ptr-write! key (bit-and (ptr-read key) (cast 248 : u8)))
                    (let
                      [high (ptr-offset key 31)]
                      (ptr-write!
                        high
                        (bit-or
                          (bit-and (ptr-read high) (cast 127 : u8))
                          (cast 64 : u8)))))
                  (match (scratch-new)
                    [(SecretBytesErr error)
                      (secret.close-fixed expanded)
                      (Ed25519SignerErr (Ed25519SignerStorage error))]
                    [(SecretBytesOk owned)
                      (let
                        [derived : PointResult
                          (with
                            ([scratch owned secret.close-bytes])
                            (match (unsafe
                              (secret.bytes-write-pointer
                                (&mut scratch)
                                0
                                (scratch-bytes)))
                              [(SecretWriteErr error) (PointErr error)]
                              [(SecretWriteOk base)
                                (let
                                  [payload
                                    (unsafe
                                      (ptr-offset base (fe.secret-wide-bytes)))]
                                  (unsafe
                                    (secret.copy-secret-range!
                                      (ptr-cast key : (Ptr u8))
                                      (ptr-offset payload (scalar-offset))
                                      32)
                                    (fixed-base! (&mut scratch) payload)))]))]
                        (match derived
                          [(PointErr error)
                            (secret.close-fixed expanded)
                            (Ed25519SignerErr (Ed25519SignerStorage error))]
                          [(PointOk public)
                            (match (unsafe
                              (secret.transfer-fixed expanded (secret.Secret64)))
                              [(SecretNominalErr error)
                                (Ed25519SignerErr (Ed25519SignerStorage error))]
                              [(SecretNominalOk nominal)
                                (Ed25519SignerOk (Ed25519Signer nominal public))])]))])]))])]
      (scrub.tree!)
      result)))

;: Construct a signer by consuming an exact 32-byte seed. The seed owner is
;: wiped and closed on every outcome; no copy of it is retained.
(define (signer-from-seed [seed : secret.SecretFixed]) : Ed25519SignerResult
  (let
    [result
      ((lambda ([owned : secret.SecretFixed]) : Ed25519SignerResult
          (with
            ([seed owned secret.close-fixed])
            (let
              [length (secret.fixed-length (& seed))]
              (if (!= length 32)
                (Ed25519SignerErr (Ed25519PrivateWrongLength length))
                (match (unsafe
                  (secret.fixed-read-pointer (& seed) 0 32))
                  [(SecretReadErr error)
                    (Ed25519SignerErr (Ed25519SignerStorage error))]
                  [(SecretReadOk data)
                    (unsafe
                      (expand-seed data))])))))
        seed)]
    (scrub.tree!)
    result))

;: Construct a signer from OpenSSH's 64-byte `seed || public` private value,
;: consumed and wiped on every outcome, with the inner and outer public-key
;: copies from the key file. All three copies and A derived from the seed
;: are compared in fixed work; any mismatch is `Ed25519InvalidKeyPair` and
;: leaves no signer.
(define (signer-from-openssh
  [private : secret.SecretFixed]
  [inner : (& inner bytes)]
  [outer : (& outer bytes)]) : Ed25519SignerResult
  (let
    [result
      ((lambda ([owned : secret.SecretFixed]
          [inner : (& inner bytes)]
          [outer : (& outer bytes)]) : Ed25519SignerResult
          (with
            ([private owned secret.close-fixed])
            (let
              [length (secret.fixed-length (& private))]
              (cond
                [(!= length 64)
                  (Ed25519SignerErr (Ed25519PrivateWrongLength length))]
                [(or
                    (!= (byte_buf.bytes-length inner) 32)
                    (!= (byte_buf.bytes-length outer) 32))
                  (Ed25519SignerErr (Ed25519InvalidKeyPair))]
                [else
                  (match (unsafe
                    (secret.fixed-read-pointer (& private) 0 64))
                    [(SecretReadErr error)
                      (Ed25519SignerErr (Ed25519SignerStorage error))]
                    [(SecretReadOk data)
                      (match (unsafe
                        (expand-seed data))
                        [(Ed25519SignerErr error) (Ed25519SignerErr error)]
                        [(Ed25519SignerOk signer)
                          (let
                            [derived : (Array u8 32) signer.public]
                            [a : (Ptr u8)
                              (unsafe
                                (ptr-cast (ptr-addr-of derived) : (Ptr u8)))]
                            [difference : u64
                              (unsafe
                                (bit-or
                                  (secret.difference-bits
                                    (ptr-offset data 32)
                                    a
                                    32)
                                  (bit-or
                                    (secret.difference-bits
                                      (byte_buf.bytes-data inner)
                                      a
                                      32)
                                    (secret.difference-bits
                                      (byte_buf.bytes-data outer)
                                      a
                                      32))))]
                            (if (= difference (cast 0 : u64))
                              (Ed25519SignerOk signer)
                              (begin
                                (close-signer signer)
                                (Ed25519SignerErr (Ed25519InvalidKeyPair)))))])])]))))
        private
        inner
        outer)]
    (scrub.tree!)
    result))

;: The signer's public key A, valid under strict-v1.
(define (signer-public-key [signer : (& Ed25519Signer)]) : Ed25519PublicKey
  (Ed25519PublicKey signer.public))

;: Test-only fault injection: a nonzero value flips that bit of the
;: candidate before pairwise verification.
(cfg
  test
  (define sign-fault : i64
    0))

;: The candidate `R || S` for `message`, computed in one scratch owner.
(unsafe
  (define (sign-candidate
    [key : (Ptr u8)]
    [public : (Array u8 32)]
    [message : (& bytes)]
    [candidate : (MutPtr u8)]) : Ed25519SignResult
    (match (scratch-new)
      [(SecretBytesErr error) (Ed25519SignErr (Ed25519SignStorage error))]
      [(SecretBytesOk owned)
        (with
          ([scratch owned secret.close-bytes])
          (match (unsafe
            (secret.bytes-write-pointer (&mut scratch) 0 (scratch-bytes)))
            [(SecretWriteErr error) (Ed25519SignErr (Ed25519SignStorage error))]
            [(SecretWriteOk base)
              (let
                [payload
                  (unsafe
                    (ptr-offset base (fe.secret-wide-bytes)))]
                [a : (Array u8 32) public]
                ; r = SHA-512(prefix || M) mod L.
                (match (unsafe
                  (hash-scalar!
                    payload
                    (ptr-offset key 32)
                    (ptr-null : (Ptr u8))
                    message
                    (scalar-offset)))
                  [(Sha512UpdateErr error)
                    (Ed25519SignErr (Ed25519SignHash error))]
                  [(Sha512UpdateOk)
                    ; r is already at the scalar offset.
                    (match (unsafe
                      (fixed-base! (&mut scratch) payload))
                      [(PointErr error)
                        (Ed25519SignErr (Ed25519SignStorage error))]
                      [(PointOk _)
                        ; k = SHA-512(R || A || M) mod L; S = r + k s mod L.
                        (match (unsafe
                          (hash-scalar!
                            payload
                            (ptr-cast
                              (ptr-offset payload (point-offset))
                              : (Ptr u8))
                            (ptr-cast (ptr-addr-of a) : (Ptr u8))
                            message
                            (challenge-offset)))
                          [(Sha512UpdateErr error)
                            (Ed25519SignErr (Ed25519SignHash error))]
                          [(Sha512UpdateOk)
                            (unsafe
                              (scalar-mul-add!
                                (ptr-offset payload (response-offset))
                                (ptr-cast
                                  (ptr-offset payload (challenge-offset))
                                  : (Ptr u8))
                                key
                                (ptr-cast
                                  (ptr-offset payload (scalar-offset))
                                  : (Ptr u8))
                                (ptr-cast
                                  (ptr-offset payload (work-offset))
                                  : (MutPtr u64)))
                              (secret.copy-secret-range!
                                (ptr-cast
                                  (ptr-offset payload (point-offset))
                                  : (Ptr u8))
                                candidate
                                32)
                              (secret.copy-secret-range!
                                (ptr-cast
                                  (ptr-offset payload (response-offset))
                                  : (Ptr u8))
                                (ptr-offset candidate 32)
                                32))
                            (Ed25519Signed (make-array u8 64))])])]))]))])))

;: Close an expanded handle at the call site while the signer is borrowed.
;: The opaque signer pattern confines this expansion to the defining family.
(defmacro (close-expanded! [signer : Expr]) : unit
  `(match ,signer
    [(Ed25519Signer expanded _)
      (match (& expanded.handle)
        [(secret.SecretNominalHandle storage generation)
          (secret.nominal-handle-close
            (secret.SecretNominalHandle storage generation))])]))

;: Wipe the expanded key in place. Subsequent signing and cleanup are safe.
(define (retire-signer! [signer : (&mut Ed25519Signer)]) : unit
  (unsafe
    (close-expanded! (& (deref signer)))))

(cfg
  test
  (define (signer-retired? [signer : (& Ed25519Signer)]) : bool
    (not
      (unsafe
        (secret.nominal-live? (& signer.expanded.handle))))))

;: Sign the exact message bytes with pure Ed25519. Deterministic; no RNG.
;: The completed signature is checked with `verify` against the signer's
;: key before release. A failed check releases nothing, wipes the
;: candidate and closes the signer (`Ed25519SignFault`).
(define (sign [signer : (&mut Ed25519Signer)] [message : (& message bytes)]) : Ed25519SignResult
  (let
    [result
      ((lambda ([signer : (&mut Ed25519Signer)] [message : (& message bytes)]) : Ed25519SignResult
          (match (unsafe
            (secret.nominal-read-pointer (& signer.expanded) 0 64))
            [(SecretReadErr _) (Ed25519SignErr (Ed25519SignerUnusable))]
            [(SecretReadOk key)
              (let
                [candidate : (Array u8 64) (make-array u8 64)]
                [out : (MutPtr u8)
                  (unsafe
                    (ptr-cast (ptr-addr-of candidate) : (MutPtr u8)))]
                (match (unsafe
                  (sign-candidate key signer.public message out))
                  [(Ed25519SignErr error)
                    (unsafe
                      (secret.wipe-words! (ptr-cast out : (MutPtr u64)) 8))
                    (Ed25519SignErr error)]
                  [(Ed25519Signed _)
                    (cfg
                      test
                      (when
                        (> sign-fault 0)
                        (set!
                          (array-ref candidate (/ sign-fault 8))
                          (bit-xor
                            (array-ref candidate (/ sign-fault 8))
                            (cast (shl 1 (% sign-fault 8)) : u8))))
                      unit)
                    (match (verify
                      (Ed25519PublicKey signer.public)
                      message
                      (__tl_bytes-view candidate 0 64))
                      [(Ed25519Valid) (Ed25519Signed candidate)]
                      [_
                        (unsafe
                          (secret.wipe-words! (ptr-cast out : (MutPtr u64)) 8)
                          (close-expanded! (& (deref signer))))
                        (Ed25519SignErr (Ed25519SignFault))])]))]))
        signer
        message)]
    (scrub.tree!)
    result))

(cfg test (import stdlib.io))

;: Assert that `count` bytes at `p`, captured while their owner was live,
;: now read as zero.
(cfg
  test
  (unsafe
    (define (check-wiped! [p : (Ptr u8)] [count : i64] [label : String]) : unit
      (let
        [bits : i64 0]
        (for [i (iterator.range 0 count)]
          (set!
            bits
            (bit-or
              bits
              (cast
                (unsafe
                  (ptr-read (ptr-offset p i)))
                : i64))))
        (test.assert-i64-eq bits 0 label)))))

;: A signer from RFC 8032 TEST 1's seed, and the seed's storage.
(cfg
  test
  (unsafe
    (define (test-signer [seed-wiped : (&mut (Ptr u8))]) : Ed25519SignerResult
      (let
        [seed : (Array u8 32)
          (le-bytes
            (cast 0x605afdef9db1619d : u64)
            (cast 0xc42cec92f44a84ba : u64)
            (cast 0x1969327b69c54944 : u64)
            (cast 0x607fae1c03ac3b70 : u64))]
        (match (secret.fixed-from-bytes
          (secret.Secret32)
          (__tl_bytes-view seed 0 32))
          [(SecretFixedErr _) (io.panic "seed owner")]
          [(SecretFixedOk owned)
            (match (unsafe
              (secret.fixed-read-pointer (& owned) 0 32))
              [(SecretReadErr _)
                (secret.close-fixed owned)
                (io.panic "seed range")]
              [(SecretReadOk data)
                (set! (deref seed-wiped) data)
                (signer-from-seed owned)])])))))

;; The seed is wiped once expanded; close and early-return cleanup wipe the
;; expanded key.
(test
  ed25519-signer-wipes
  (let
    [seed : (Ptr u8)
      (unsafe
        (ptr-null : (Ptr u8)))]
    [mode : i64 0]
    (while (< mode 3)
      (match (unsafe
        (test-signer (&mut seed)))
        [(Ed25519SignerErr _) (io.panic "test signer")]
        [(Ed25519SignerOk signer)
          (unsafe
            (check-wiped! seed 32 "consumed seed"))
          (match (unsafe
            (secret.nominal-read-pointer (& signer.expanded) 0 64))
            [(SecretReadErr _)
              (close-signer signer)
              (io.panic "expanded range")]
            [(SecretReadOk expanded)
              (test.assert-i64-eq
                (cast
                  (unsafe
                    (ptr-read (ptr-offset expanded 31)))
                  : i64)
                (cast
                  (bit-or
                    (bit-and
                      (unsafe
                        (ptr-read (ptr-offset expanded 31)))
                      (cast 127 : u8))
                    (cast 64 : u8))
                  : i64)
                "clamped high byte")
              (cond
                [(= mode 0) (close-signer signer)]
                [(= mode 1)
                  (test.assert-i64-eq (abandon-signer signer) 42 "abandoned")]
                [else
                  (with
                    ([live signer close-signer])
                    (retire-signer! (&mut live))
                    (unsafe
                      (check-wiped! expanded 64 "wiped while owner is live"))
                    (retire-signer! (&mut live))
                    (let
                      [empty : (Array u8 0) (make-array u8 0)]
                      (match (sign (&mut live) (__tl_bytes-view empty 0 0))
                        [(Ed25519SignErr (Ed25519SignerUnusable)) unit]
                        [_ (io.panic "retired signer accepted input")])))])
              (unsafe
                (check-wiped! expanded 64 "closed signer"))])])
      (set! mode (+ mode 1)))))

(cfg
  test
  (define (abandon-signer [signer : Ed25519Signer]) : i64
    (with ([owned signer close-signer]) (return 42))))

;; A candidate that fails pairwise verification is not released and closes
;; the signer: a flipped R bit (equation mismatch or noncanonical R), a
;; flipped low S bit (mismatch) and a flipped top S bit (S >= L).
(test
  ed25519-sign-fault-poisons
  (let
    [seed : (Ptr u8)
      (unsafe
        (ptr-null : (Ptr u8)))]
    [faults : (Array i64 3) (array 3 256 511)]
    [empty : (Array u8 1) (make-array u8 1)]
    (for [f (iterator.range 0 3)]
      (match (unsafe
        (test-signer (&mut seed)))
        [(Ed25519SignerErr _) (io.panic "test signer")]
        [(Ed25519SignerOk signer)
          (with
            ([live signer close-signer])
            (match (unsafe
              (secret.nominal-read-pointer (& live.expanded) 0 64))
              [(SecretReadErr _) (io.panic "expanded range")]
              [(SecretReadOk expanded)
                (set! sign-fault (array-ref faults f))
                (let
                  [first : Ed25519SignResult
                    (sign (&mut live) (__tl_bytes-view empty 0 0))]
                  (set! sign-fault 0)
                  (match first
                    [(Ed25519SignErr (Ed25519SignFault)) unit]
                    [_ (io.panic "faulty candidate released")])
                  (unsafe
                    (check-wiped! expanded 64 "poisoned signer"))
                  (match (sign (&mut live) (__tl_bytes-view empty 0 0))
                    [(Ed25519SignErr (Ed25519SignerUnusable)) unit]
                    [_ (io.panic "poisoned signer signed")]))]))]))))