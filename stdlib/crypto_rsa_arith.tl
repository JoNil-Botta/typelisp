;# Internal fixed-shape secret RSA modular arithmetic.
;#
;# This module is the audited arithmetic kernel for RSA private-key import
;# validation and blinded CRT signing. It parses no keys, samples no
;# randomness, orchestrates no CRT signature, encodes nothing and exposes no
;# raw private-key operation.
;#
;# Every secret value lives in cleanup-owned `crypto_secret` storage whose
;# width comes only from the public modulus-size class (2048, 3072, 4096 or
;# 8192 bits): factor-width values hold class/64 base-2^32 limbs, modulus-width
;# values class/32 limbs and wide values class/32 + 8 limbs. Exact factor and
;# exponent bit lengths never change an allocation, loop count, branch,
;# memory index or error category. Callers allocate a `Workspace` and every
;# owner before secret work; the kernels themselves allocate nothing, wipe the
;# whole workspace on every exit after it was written, and reject width,
;# class and alias errors before reading a secret.
;#
;# Montgomery products use CIOS with one masked final subtraction.
;# Exponentiation squares and multiplies for every bit of the padded exponent
;# and keeps the product with a masked select. Reductions of any width shift
;# in one bit at a time with a masked subtraction. The only declassified
;# values are the structural candidate check, invariant/range failures, the
;# Miller-Rabin verdict and a signature that passed the full-modulus fault
;# check.
;#
;# `CandidateModulus` carries no primality proof. Only the unsafe
;# `promote-proven-prime` contract boundary makes a `PrimeFactor`, the sole
;# context accepted by Fermat inversion and CRT recombination.
;#
;# These are source and code-shape regression guards, not a complete
;# side-channel or microarchitectural proof.
;#
;# Usage: internal RSA import/signing modules only.
(import stdlib.byte_buf as buf)
(import stdlib.crypto_rsa_core as core)
(import stdlib.crypto_secret as secret)
(import stdlib.crypto_stack_scrub as scrub)
(import stdlib.iterator)
(cfg test (import stdlib.test))

;: Public failure categories. Payloads are public widths and storage errors.
(defenum RsaArithError
  (ArithStorage secret.SecretError)
  (ArithBadClass i64)
  (ArithWidthMismatch i64 i64)
  (ArithBadExponent)
  (ArithAlias)
  (ArithInvalidCandidate)
  (ArithInvariant)
  (ArithFault))

;: A validated public modulus-size class.
(defstruct RsaArithClass
  (class-bits i64 (:opaque)))

;: Public widths derived from a class.
(defenum LimbWidth
  (FactorWidth)
  (ModulusWidth)
  (WideWidth))

;: Padded secret limbs. `limbs` is public and fixed by the class.
(defstruct SecretLimbs
  (:cleanup close-limbs)
  (value secret.SecretBytes (:owned) (:opaque))
  (limbs i64 (:opaque)))

;: Nine scratch slots of 2F+2 limbs for one class.
(defstruct Workspace
  (:cleanup close-workspace)
  (value secret.SecretBytes (:owned) (:opaque))
  (factor-limbs i64 (:opaque)))

;: Padded odd modulus, R^2 mod m, R mod m and -m^-1 mod 2^32.
(defstruct ModulusContext
  (:cleanup close-context)
  (value secret.SecretBytes (:owned) (:opaque))
  (limbs i64 (:opaque)))

;: The full-modulus Montgomery context of one checked public key (padded n,
;: R^2 and R mod n for the class radix, n0) with its public exponent and
;: octet width. Built once per key so signing never rebuilds R^2.
(defstruct KeyModulus
  (:cleanup close-key-modulus)
  (context ModulusContext (:owned) (:opaque))
  (exponent u64 (:opaque))
  (octets i64 (:opaque)))

;: An odd candidate above two. It proves nothing about primality.
(defstruct CandidateModulus
  (:cleanup close-candidate)
  (context ModulusContext (:owned) (:opaque)))

;: A factor whose primality and key relations the importer has proven.
(defstruct PrimeFactor
  (:cleanup close-prime)
  (context ModulusContext (:owned) (:opaque)))

;: A checked class.
(defenum ClassResult
  (:must-use)
  (OkClass RsaArithClass)
  (ErrClass RsaArithError))

;: Fresh zeroed storage.
(defenum StorageResult
  (:cleanup close-storage-result)
  (:must-use)
  (OkStorage secret.SecretBytes (:owned))
  (ErrStorage RsaArithError))

;: A new padded value.
(defenum LimbsResult
  (:cleanup close-limbs-result)
  (:must-use)
  (OkLimbs SecretLimbs (:owned))
  (ErrLimbs RsaArithError))

;: A new workspace.
(defenum WorkspaceResult
  (:cleanup close-workspace-result)
  (:must-use)
  (OkWorkspace Workspace (:owned))
  (ErrWorkspace RsaArithError))

;: A structurally admitted candidate.
(defenum CandidateResult
  (:cleanup close-candidate-result)
  (:must-use)
  (OkCandidate CandidateModulus (:owned))
  (ErrCandidate RsaArithError))

;: A new key modulus context.
(defenum KeyModulusResult
  (:cleanup close-key-modulus-result)
  (:must-use)
  (OkKeyModulus KeyModulus (:owned))
  (ErrKeyModulus RsaArithError))

;: A completed kernel. Failure leaves no partial result in the output.
(defenum ArithStatus
  (:must-use)
  (OkArith)
  (ErrArith RsaArithError))

;: A secret all-ones/all-zero mask.
(defenum MaskResult
  (:must-use)
  (OkMask u64)
  (ErrMask RsaArithError))

;: One Miller-Rabin round: true when the base is not a witness.
(defenum ProbeResult
  (:must-use)
  (OkProbe bool)
  (ErrProbe RsaArithError))

;: The modulus-width signature bytes, released only after the fault check.
(defenum ReleaseResult
  (:must-use)
  (OkRelease buf.ByteBuf)
  (ErrRelease RsaArithError))

;: Checked raw limb storage.
(defenum PtrResult
  (:must-use)
  (OkPtr (MutPtr u32))
  (ErrPtr RsaArithError))

;: Raw pointers of one operation. `m`, `rr` and `one` belong to the modulus.
(defstruct Frame
  (w (MutPtr u32))
  (m (MutPtr u32))
  (rr (MutPtr u32))
  (one (MutPtr u32))
  (n0 u64)
  (n i64)
  (slot i64))

;: A Frame, or a public failure raised before secret work.
(defenum FrameResult
  (:must-use)
  (OkFrame Frame)
  (ErrFrame RsaArithError))

(define limb-mask : u64
  (cast 4294967295 : u64))

;; Workspace slots: Montgomery scratch, temporary, accumulator, Montgomery
;; base, two auxiliaries, and the public modulus, R^2 and R of a fault check.
(define slot-t : i64
  0)
(define slot-tmp : i64
  1)
(define slot-acc : i64
  2)
(define slot-base : i64
  3)
(define slot-aux : i64
  4)
(define slot-aux2 : i64
  5)
(define slot-n : i64
  6)
(define slot-rr : i64
  7)
(define slot-one : i64
  8)
(define slot-count : i64
  9)
(cfg
  test
  (define mont-mul-count : i64
    0))
(cfg
  test
  (define step-count : i64
    0))

;: Read one zero-extended limb.
(defmacro (ld [p : Expr] [i : Expr]) : u64
  `(cast (ptr-read (ptr-offset ,p ,i)) : u64))

;: Store the low 32 bits of a limb.
(defmacro (st! [p : Expr] [i : Expr] [v : Expr]) : unit
  `(ptr-write! (ptr-offset ,p ,i) (cast ,v : u32)))

;: Limb `i` of an `n`-limb value, zero past its public width.
(defmacro (ldz [p : Expr] [i : Expr] [n : Expr]) : u64
  `(if (< ,i ,n)
    (ld ,p ,i)
    (cast 0 : u64)))

;: Copy `n` limbs.
(unsafe
  (define (copy! [dst : (MutPtr u32)] [src : (MutPtr u32)] [n : i64]) : unit
    (unsafe
      (for [i (iterator.range 0 n)]
        (st! dst i (ld src i))))))

;: Store a public small value in `n` limbs.
(unsafe
  (define (set-small! [dst : (MutPtr u32)] [n : i64] [value : u64]) : unit
    (unsafe
      (for [i (iterator.range 0 n)]
        (st!
          dst
          i
          (cond [(= i 0) value] [(= i 1) (shr value 32)] [else (cast 0 : u64)]))))))

;: out = a - b over `n` limbs; return the final borrow bit.
(unsafe
  (define (sub-limbs!
    [out : (MutPtr u32)]
    [a : (MutPtr u32)]
    [b : (MutPtr u32)]
    [n : i64]) : u64
    (unsafe
      (let
        [borrow : u64 0]
        (for [i (iterator.range 0 n)]
          (let
            [difference : u64 (- (- (ld a i) (ld b i)) borrow)]
            (st! out i difference)
            (set! borrow (shr difference 63))))
        borrow))))

;: out = a where `mask` is all ones, otherwise b, limb by limb.
(unsafe
  (define (select-limbs!
    [mask : u64]
    [out : (MutPtr u32)]
    [a : (MutPtr u32)]
    [b : (MutPtr u32)]
    [n : i64]) : unit
    (unsafe
      (for [i (iterator.range 0 n)]
        (st! out i (secret.select-u64 mask (ld a i) (ld b i)))))))

;: All ones when the zero-extended values differ.
(unsafe
  (define (difference-mask
    [a : (MutPtr u32)]
    [an : i64]
    [b : (MutPtr u32)]
    [bn : i64]) : u64
    (unsafe
      (let
        [bits : u64 0]
        (for [i (iterator.range 0 (max an bn))]
          (set! bits (bit-or bits (bit-xor (ldz a i an) (ldz b i bn)))))
        (secret.nonzero-mask-u64 bits)))))

;: All ones when zero-extended a < b, from the final borrow of a - b.
(unsafe
  (define (less-mask
    [a : (MutPtr u32)]
    [an : i64]
    [b : (MutPtr u32)]
    [bn : i64]) : u64
    (unsafe
      (let
        [borrow : u64 0]
        (for [i (iterator.range 0 (max an bn))]
          (set! borrow (shr (- (- (ldz a i an) (ldz b i bn)) borrow) 63)))
        (secret.mask-u64 borrow)))))

;: All ones when every limb is zero.
(unsafe
  (define (zero-mask [a : (MutPtr u32)] [n : i64]) : u64
    (unsafe
      (let
        [bits : u64 0]
        (for [i (iterator.range 0 n)]
          (set! bits (bit-or bits (ld a i))))
        (bit-not (secret.nonzero-mask-u64 bits))))))

;: The larger public width.
(define (max [a : i64] [b : i64]) : i64
  (if (< a b)
    b
    a))

;: CIOS Montgomery product out = a*b/R mod m, radix 2^32, R = 2^(32n).
;: Inputs below m keep t below 2m in n+1 limbs; one masked subtraction
;: finishes. `t` holds n+2 limbs. `out` may alias `a` or `b`.
(unsafe
  (define (mont-mul!
    [out : (MutPtr u32)]
    [a : (MutPtr u32)]
    [b : (MutPtr u32)]
    [m : (MutPtr u32)]
    [n0 : u64]
    [t : (MutPtr u32)]
    [n : i64]) : unit
    (unsafe
      (cfg test (set! mont-mul-count (+ mont-mul-count 1)))
      (for [i (iterator.range 0 (+ n 2))]
        (st! t i 0))
      (for [i (iterator.range 0 n)]
        (let
          [factor : u64 (ld b i)]
          [carry : u64 0]
          (for [j (iterator.range 0 n)]
            (let
              [sum : u64 (+ (+ (ld t j) (* (ld a j) factor)) carry)]
              (st! t j sum)
              (set! carry (shr sum 32))))
          (let
            [top : u64 (+ (ld t n) carry)]
            (st! t n top)
            (st! t (+ n 1) (shr top 32)))
          (let
            [q : u64 (bit-and (* (ld t 0) n0) limb-mask)]
            [reduction-carry : u64 (shr (+ (ld t 0) (* q (ld m 0))) 32)]
            (for [j (iterator.range 1 n)]
              (let
                [sum : u64 (+ (+ (ld t j) (* q (ld m j))) reduction-carry)]
                (st! t (- j 1) sum)
                (set! reduction-carry (shr sum 32))))
            (let
              [top : u64 (+ (ld t n) reduction-carry)]
              (st! t (- n 1) top)
              (st! t n (+ (ld t (+ n 1)) (shr top 32)))))))
      (let
        [borrow : u64 (sub-limbs! out t m n)]
        [keep : u64 (secret.mask-u64 (shr (- (ld t n) borrow) 63))]
        (select-limbs! keep out t out n)))))

;: acc = 2*acc + bit mod m for acc below m, with one masked subtraction.
(unsafe
  (define (double-add!
    [acc : (MutPtr u32)]
    [bit : u64]
    [m : (MutPtr u32)]
    [tmp : (MutPtr u32)]
    [n : i64]) : unit
    (unsafe
      (cfg test (set! step-count (+ step-count 1)))
      (let
        [carry : u64 bit]
        (for [i (iterator.range 0 n)]
          (let
            [value : u64 (ld acc i)]
            (st! acc i (bit-or (shl value 1) carry))
            (set! carry (shr value 31))))
        (let
          [borrow : u64 (sub-limbs! tmp acc m n)]
          [keep : u64 (secret.mask-u64 (shr (- carry borrow) 63))]
          (select-limbs! keep acc acc tmp n))))))

;: acc = x mod m for any nonzero m, shifting in every bit of x's public width.
(unsafe
  (define (reduce-raw!
    [acc : (MutPtr u32)]
    [x : (MutPtr u32)]
    [xn : i64]
    [m : (MutPtr u32)]
    [tmp : (MutPtr u32)]
    [n : i64]) : unit
    (unsafe
      (set-small! acc n 0)
      (for [i (iterator.range 0 (* 32 xn))]
        (let
          [index : i64 (- (- (* 32 xn) 1) i)]
          (double-add!
            acc
            (bit-and (shr (ld x (/ index 32)) (% index 32)) 1)
            m
            tmp
            n))))))

;: out = a - b mod m for a, b below m: subtract, then add back m masked.
(unsafe
  (define (mod-sub-raw!
    [out : (MutPtr u32)]
    [a : (MutPtr u32)]
    [b : (MutPtr u32)]
    [m : (MutPtr u32)]
    [n : i64]) : unit
    (unsafe
      (let
        [mask : u64 (secret.mask-u64 (sub-limbs! out a b n))]
        [carry : u64 0]
        (for [i (iterator.range 0 n)]
          (let
            [sum : u64 (+ (+ (ld out i) (bit-and mask (ld m i))) carry)]
            (st! out i sum)
            (set! carry (shr sum 32))))))))

;: acc = base^e in the Montgomery domain. Every one of the 32*en exponent
;: bits squares, multiplies and selects; no bit picks a branch or an index.
(unsafe
  (define (mont-exp!
    [acc : (MutPtr u32)]
    [base : (MutPtr u32)]
    [e : (MutPtr u32)]
    [en : i64]
    [f : Frame]) : unit
    (unsafe
      (let
        [t : (MutPtr u32) (slot f slot-t)]
        [tmp : (MutPtr u32) (slot f slot-tmp)]
        (copy! acc f.one f.n)
        (for [i (iterator.range 0 (* 32 en))]
          (let
            [index : i64 (- (- (* 32 en) 1) i)]
            [bit : u64 (bit-and (shr (ld e (/ index 32)) (% index 32)) 1)]
            (mont-mul! acc acc acc f.m f.n0 t f.n)
            (mont-mul! tmp acc base f.m f.n0 t f.n)
            (select-limbs! (secret.mask-u64 bit) acc tmp acc f.n)))))))

;: -m^-1 mod 2^32 for odd `low` by five Newton steps (3 -> 96 bits).
(define (n0-inverse [low : u64]) : u64
  (let
    [x : u64 low]
    (for [_ (iterator.range 0 5)]
      (set! x (* x (- (cast 2 : u64) (* low x)))))
    (bit-and (- (cast 0 : u64) x) limb-mask)))

;: Slot `k` of a frame's workspace.
(unsafe
  (define (slot [f : Frame] [k : i64]) : (MutPtr u32)
    (unsafe
      (ptr-offset f.w (* k f.slot)))))

;: out = a/R mod m: the Montgomery product with ordinary one.
(unsafe
  (define (from-mont! [out : (MutPtr u32)] [a : (MutPtr u32)] [f : Frame]) : unit
    (unsafe
      (let
        [unit-slot : (MutPtr u32) (slot f slot-aux2)]
        (set-small! unit-slot f.n 1)
        (mont-mul! out a unit-slot f.m f.n0 (slot f slot-t) f.n)))))

;: Volatile-wipe every workspace slot and reclaim retired kernel frames.
(unsafe
  (define (finish! [f : Frame]) : unit
    (unsafe
      (secret.wipe-words!
        (ptr-cast f.w : (MutPtr u64))
        (/ (* slot-count f.slot) 2)))
    (scrub.tree!)))

;: Declassify one mask.
(define (set? [mask : u64]) : bool
  (!= mask (cast 0 : u64)))

;: Fail with an invariant error unless `mask` is all ones.
(define (require [mask : u64]) : ArithStatus
  (if (set? mask)
    (OkArith)
    (ErrArith (ArithInvariant))))

;: Fail unless a public width matches.
(define (require-width [expected : i64] [actual : i64]) : ArithStatus
  (if (= expected actual)
    (OkArith)
    (ErrArith (ArithWidthMismatch expected actual))))

;: Fail when two owners share storage.
(define (require-distinct [a : (& SecretLimbs)] [b : (& SecretLimbs)]) : ArithStatus
  (if (= a.value.handle.storage b.value.handle.storage)
    (ErrArith (ArithAlias))
    (OkArith)))

;: Checked read pointer to `count` limbs.
(unsafe
  (define (read-limbs [owner : (& secret.SecretBytes)] [count : i64]) : PtrResult
    (match (unsafe
      (secret.bytes-read-pointer owner 0 (* 4 count)))
      [(SecretReadOk data)
        (OkPtr
          (unsafe
            (ptr-cast data : (MutPtr u32))))]
      [(SecretReadErr error) (ErrPtr (ArithStorage error))])))

;: Checked write pointer to `count` limbs.
(unsafe
  (define (write-limbs [owner : (&mut secret.SecretBytes)] [count : i64]) : PtrResult
    (match (unsafe
      (secret.bytes-write-pointer owner 0 (* 4 count)))
      [(SecretWriteOk data)
        (OkPtr
          (unsafe
            (ptr-cast data : (MutPtr u32))))]
      [(SecretWriteErr error) (ErrPtr (ArithStorage error))])))

;: Zeroed live storage of exactly `bytes` initialized bytes.
(define (zeroed-storage [bytes : i64]) : StorageResult
  (match (secret.bytes-new bytes)
    [(SecretBytesErr error) (ErrStorage (ArithStorage error))]
    [(SecretBytesOk owned)
      (let
        [storage owned]
        (match (unsafe
          (secret.bytes-set-length! (&mut storage) bytes))
          [(SecretErr error)
            (secret.close-bytes storage)
            (ErrStorage (ArithStorage error))]
          [(SecretOk) (OkStorage storage)]))]))

;: The class of a checked public key.
(define (class-of-key [key : (& core.RsaPublicKey)]) : ClassResult
  (if (core.public-key-state-valid? key)
    (class-for-bits (core.modulus-class-bits key))
    (ErrClass (ArithBadClass 0))))

;: One of the four admitted public classes.
(define (class-for-bits [bits : i64]) : ClassResult
  (if (and
    (> (core.class-limbs-for-bits bits) 0)
    (= (core.class-bits-for-limbs (core.class-limbs-for-bits bits)) bits))
    (OkClass (RsaArithClass bits))
    (ErrClass (ArithBadClass bits))))

;: Public bits of a class.
(define (class-bits [class : RsaArithClass]) : i64
  class.class-bits)

;: Limbs of a public width.
(define (width-limbs [class : RsaArithClass] [width : LimbWidth]) : i64
  (match width
    [(FactorWidth) (/ class.class-bits 64)]
    [(ModulusWidth) (/ class.class-bits 32)]
    [(WideWidth) (+ (/ class.class-bits 32) 8)]))

;: Public limb count of a value.
(define (limb-count [value : (& SecretLimbs)]) : i64
  value.limbs)

;: A zero value of a public width.
(define (limbs-new [class : RsaArithClass] [width : LimbWidth]) : LimbsResult
  (let
    [count : i64 (width-limbs class width)]
    (OkLimbs (SecretLimbs (try (zeroed-storage (* 4 count))) count))))

;: Load a big-endian secret of at most the width's bytes, left-padded.
;: The source length is public owner metadata, never a secret.
(define (limbs-from-secret-be
  [class : RsaArithClass]
  [width : LimbWidth]
  [source : (& secret.SecretBytes)]) : LimbsResult
  (let
    [count : i64 (width-limbs class width)]
    [length : i64 (secret.bytes-length source)]
    (when
      (or (< length 1) (> length (* 4 count)))
      (return (ErrLimbs (ArithWidthMismatch (* 4 count) length))))
    (let
      [owned (try (zeroed-storage (* 4 count)))]
      [value : SecretLimbs (SecretLimbs owned count)]
      (match (unsafe
        (secret.bytes-read-pointer source 0 length))
        [(SecretReadErr error)
          (close-limbs value)
          (ErrLimbs (ArithStorage error))]
        [(SecretReadOk data)
          (match (unsafe
            (write-limbs (&mut value.value) count))
            [(ErrPtr error)
              (close-limbs value)
              (ErrLimbs error)]
            [(OkPtr out)
              (unsafe
                (for [i (iterator.range 0 length)]
                  (let
                    [byte : u64
                      (cast
                        (ptr-read (ptr-offset data (- (- length 1) i)))
                        : u64)]
                    (st!
                      out
                      (/ i 4)
                      (bit-or (ld out (/ i 4)) (shl byte (* 8 (% i 4))))))))
              (OkLimbs value)])]))))

;: Load public big-endian bytes, such as a message representative.
(define (limbs-from-public-be
  [class : RsaArithClass]
  [width : LimbWidth]
  [source : (& bytes)]) : LimbsResult
  (match (secret.bytes-from-bytes source (* 4 (width-limbs class width)))
    [(SecretBytesErr error) (ErrLimbs (ArithStorage error))]
    [(SecretBytesOk owned)
      (with
        ([staged owned secret.close-bytes])
        (limbs-from-secret-be class width (& staged)))]))

;: Set a value to a public small integer.
(define (limbs-set-small! [out : (&mut SecretLimbs)] [value : u64]) : ArithStatus
  (let
    [o
      (try
        (unsafe
          (write-limbs (&mut out.value) out.limbs)))]
    (unsafe
      (set-small! o out.limbs value))
    (OkArith)))

;: All ones when the zero-extended values are equal, in fixed work.
(define (limbs-equal-mask [a : (& SecretLimbs)] [b : (& SecretLimbs)]) : MaskResult
  (let
    [x
      (try
        (unsafe
          (read-limbs (& a.value) a.limbs)))]
    [y
      (try
        (unsafe
          (read-limbs (& b.value) b.limbs)))]
    (OkMask
      (bit-not
        (unsafe
          (difference-mask x a.limbs y b.limbs))))))

;: All ones when zero-extended a < b, in fixed work.
(define (limbs-less-mask [a : (& SecretLimbs)] [b : (& SecretLimbs)]) : MaskResult
  (let
    [x
      (try
        (unsafe
          (read-limbs (& a.value) a.limbs)))]
    [y
      (try
        (unsafe
          (read-limbs (& b.value) b.limbs)))]
    (OkMask
      (unsafe
        (less-mask x a.limbs y b.limbs)))))

;: out = a where `mask` is all ones, otherwise b. All widths are equal.
(define (limbs-select!
  [mask : u64]
  [out : (&mut SecretLimbs)]
  [a : (& SecretLimbs)]
  [b : (& SecretLimbs)]) : ArithStatus
  (try (require-width out.limbs a.limbs))
  (try (require-width out.limbs b.limbs))
  (try (require-distinct out a))
  (try (require-distinct out b))
  (let
    [o
      (try
        (unsafe
          (write-limbs (&mut out.value) out.limbs)))]
    [x
      (try
        (unsafe
          (read-limbs (& a.value) a.limbs)))]
    [y
      (try
        (unsafe
          (read-limbs (& b.value) b.limbs)))]
    (unsafe
      (select-limbs! mask o x y out.limbs))
    (OkArith)))

;: out = a*b by fixed schoolbook multiplication; out has a+b limbs or more.
(define (limbs-mul!
  [out : (&mut SecretLimbs)]
  [a : (& SecretLimbs)]
  [b : (& SecretLimbs)]) : ArithStatus
  (when
    (< out.limbs (+ a.limbs b.limbs))
    (return (ErrArith (ArithWidthMismatch (+ a.limbs b.limbs) out.limbs))))
  (try (require-distinct out a))
  (try (require-distinct out b))
  (let
    [o
      (try
        (unsafe
          (write-limbs (&mut out.value) out.limbs)))]
    [x
      (try
        (unsafe
          (read-limbs (& a.value) a.limbs)))]
    [y
      (try
        (unsafe
          (read-limbs (& b.value) b.limbs)))]
    (unsafe
      (set-small! o out.limbs 0)
      (for [i (iterator.range 0 a.limbs)]
        (let
          [factor : u64 (ld x i)]
          [carry : u64 0]
          (for [j (iterator.range 0 b.limbs)]
            (let
              [sum : u64 (+ (+ (ld o (+ i j)) (* factor (ld y j))) carry)]
              (st! o (+ i j) sum)
              (set! carry (shr sum 32))))
          (st! o (+ i b.limbs) carry))))
    (scrub.tree!)
    (OkArith)))

;: out = a - k for a public small k. Underflow fails before any write.
(define (limbs-sub-small!
  [out : (&mut SecretLimbs)]
  [a : (& SecretLimbs)]
  [k : u64]) : ArithStatus
  (try (require-width out.limbs a.limbs))
  (try (require-distinct out a))
  (let
    [o
      (try
        (unsafe
          (write-limbs (&mut out.value) out.limbs)))]
    [x
      (try
        (unsafe
          (read-limbs (& a.value) a.limbs)))]
    [n : i64 a.limbs]
    [small : (Array u32 2) (array (cast k : u32) (cast (shr k 32) : u32))]
    [y : (MutPtr u32)
      (unsafe
        (ptr-cast (ptr-addr-of small) : (MutPtr u32)))]
    (try
      (require
        (bit-not
          (unsafe
            (less-mask x n y 2)))))
    (unsafe
      (let
        [borrow : u64 0]
        (for [i (iterator.range 0 n)]
          (let
            [difference : u64 (- (- (ld x i) (ldz y i 2)) borrow)]
            (st! o i difference)
            (set! borrow (shr difference 63))))))
    (OkArith)))

;: out = a + k for a public small k. Overflow fails before any write.
(define (limbs-add-small!
  [out : (&mut SecretLimbs)]
  [a : (& SecretLimbs)]
  [k : u64]) : ArithStatus
  (try (require-width out.limbs a.limbs))
  (try (require-distinct out a))
  (let
    [o
      (try
        (unsafe
          (write-limbs (&mut out.value) out.limbs)))]
    [x
      (try
        (unsafe
          (read-limbs (& a.value) a.limbs)))]
    [n : i64 a.limbs]
    [small : (Array u32 2) (array (cast k : u32) (cast (shr k 32) : u32))]
    [y : (MutPtr u32)
      (unsafe
        (ptr-cast (ptr-addr-of small) : (MutPtr u32)))]
    [carry : u64 0]
    (unsafe
      (for [i (iterator.range 0 n)]
        (set! carry (shr (+ (+ (ld x i) (ldz y i 2)) carry) 32))))
    (try (require (bit-not (secret.mask-u64 carry))))
    (set! carry 0)
    (unsafe
      (for [i (iterator.range 0 n)]
        (let
          [sum : u64 (+ (+ (ld x i) (ldz y i 2)) carry)]
          (st! o i sum)
          (set! carry (shr sum 32)))))
    (OkArith)))

;: out = |a - b| in fixed work: both differences are formed and the masked
;: a < b comparison selects one. `out` has the wider operand's width.
(define (limbs-abs-diff!
  [out : (&mut SecretLimbs)]
  [a : (& SecretLimbs)]
  [b : (& SecretLimbs)]) : ArithStatus
  (try (require-width (max a.limbs b.limbs) out.limbs))
  (try (require-distinct out a))
  (try (require-distinct out b))
  (let
    [o
      (try
        (unsafe
          (write-limbs (&mut out.value) out.limbs)))]
    [x
      (try
        (unsafe
          (read-limbs (& a.value) a.limbs)))]
    [y
      (try
        (unsafe
          (read-limbs (& b.value) b.limbs)))]
    [swap : u64
      (unsafe
        (less-mask x a.limbs y b.limbs))]
    [borrow-ab : u64 0]
    [borrow-ba : u64 0]
    (unsafe
      (for [i (iterator.range 0 out.limbs)]
        (let
          [xi : u64 (ldz x i a.limbs)]
          [yi : u64 (ldz y i b.limbs)]
          [ab : u64 (- (- xi yi) borrow-ab)]
          [ba : u64 (- (- yi xi) borrow-ba)]
          (st! o i (secret.select-u64 swap ba ab))
          (set! borrow-ab (shr ab 63))
          (set! borrow-ba (shr ba 63)))))
    (OkArith)))

;: Wipe and close a value in place while its owner stays borrowed, such as
;: on a detected fault. Later kernel reads fail; the owner's cleanup is a
;: no-op.
(define (limbs-retire! [value : (&mut SecretLimbs)]) : unit
  (unsafe
    (secret.storage-close
      (secret.SecretHandle
        value.value.handle.storage
        value.value.handle.generation))))

;: Wipe and close a proven factor's context in place, as `limbs-retire!`.
(define (prime-retire! [prime : (&mut PrimeFactor)]) : unit
  (unsafe
    (secret.storage-close
      (secret.SecretHandle
        prime.context.value.handle.storage
        prime.context.value.handle.generation))))

;: A workspace for every kernel of one class.
(define (workspace-new [class : RsaArithClass]) : WorkspaceResult
  (let
    [factor : i64 (width-limbs class (FactorWidth))]
    [slot : i64 (+ (* 2 factor) 2)]
    (OkWorkspace
      (Workspace (try (zeroed-storage (* 4 (* slot-count slot)))) factor))))

;: Workspace pointers with no modulus.
(unsafe
  (define (workspace-frame [ws : (&mut Workspace)]) : FrameResult
    (let
      [slot : i64 (+ (* 2 ws.factor-limbs) 2)]
      [w
        (try
          (unsafe
            (write-limbs (&mut ws.value) (* slot-count slot))))]
      (OkFrame (Frame w w w w (cast 0 : u64) 0 slot)))))

;: Workspace and modulus pointers of a context of `expected` limbs.
(unsafe
  (define (frame-of
    [ws : (&mut Workspace)]
    [ctx : (& ModulusContext)]
    [expected : i64]) : FrameResult
    (when
      (!= expected ctx.limbs)
      (return (ErrFrame (ArithWidthMismatch expected ctx.limbs))))
    (let
      [base : Frame
        (try
          (unsafe
            (workspace-frame ws)))]
      [n : i64 ctx.limbs]
      [c
        (try
          (unsafe
            (read-limbs (& ctx.value) (+ (* 3 n) 1))))]
      (OkFrame
        (unsafe
          (Frame
            base.w
            c
            (ptr-offset c n)
            (ptr-offset c (* 2 n))
            (ld c (* 3 n))
            n
            base.slot))))))

;: Workspace and modulus pointers of one factor context.
(unsafe
  (define (context-frame [ws : (&mut Workspace)] [ctx : (& ModulusContext)]) : FrameResult
    (unsafe
      (frame-of ws ctx ws.factor-limbs))))

;: Workspace and modulus pointers of a key's full-modulus context.
(unsafe
  (define (key-frame [ws : (&mut Workspace)] [modulus : (& KeyModulus)]) : FrameResult
    (unsafe
      (frame-of ws (& modulus.context) (* 2 ws.factor-limbs)))))

;: out = 2^(64n) mod m, then R mod m; m is odd and above two.
(unsafe
  (define (montgomery-setup! [f : Frame]) : unit
    (unsafe
      (set-small! f.rr f.n 1)
      (for [_ (iterator.range 0 (* 64 f.n))]
        (double-add! f.rr 0 f.m (slot f slot-tmp) f.n))
      (set-small! (slot f slot-aux) f.n 1)
      (mont-mul! f.one (slot f slot-aux) f.rr f.m f.n0 (slot f slot-t) f.n))))

;: Fill a fresh context from an admitted candidate's `n` source limbs.
(unsafe
  (define (fill-context!
    [ws : (&mut Workspace)]
    [ctx : (&mut ModulusContext)]
    [source : (MutPtr u32)]) : ArithStatus
    (let
      [base : Frame
        (try
          (unsafe
            (workspace-frame ws)))]
      [n : i64 ctx.limbs]
      [c
        (try
          (unsafe
            (write-limbs (&mut ctx.value) (+ (* 3 n) 1))))]
      [f : Frame
        (unsafe
          (Frame
            base.w
            c
            (ptr-offset c n)
            (ptr-offset c (* 2 n))
            (n0-inverse (ld source 0))
            n
            base.slot))]
      (unsafe
        (copy! c source n)
        (st! c (* 3 n) f.n0)
        (montgomery-setup! f)
        (finish! f))
      (OkArith))))

;: Fill a fresh full-width context from a checked key's public modulus. R^2
;: and R are computed for the class radix R = 2^(32n): the core's R^2 uses
;: the modulus's own limb count, which is smaller when n is shorter than its
;: class.
(unsafe
  (define (fill-key-context!
    [ws : (&mut Workspace)]
    [ctx : (&mut ModulusContext)]
    [key : (& core.RsaPublicKey)]) : ArithStatus
    (let
      [base : Frame
        (try
          (unsafe
            (workspace-frame ws)))]
      [n : i64 ctx.limbs]
      [c
        (try
          (unsafe
            (write-limbs (&mut ctx.value) (+ (* 3 n) 1))))]
      [f : Frame
        (unsafe
          (Frame
            base.w
            c
            (ptr-offset c n)
            (ptr-offset c (* 2 n))
            key.n0-inverse
            n
            base.slot))]
      (unsafe
        (for [i (iterator.range 0 n)]
          (st! c i (array-ref key.modulus.limbs i)))
        (st! c (* 3 n) f.n0)
        (montgomery-setup! f)
        (finish! f))
      (OkArith))))

;: Build the full-modulus context of a checked key whose class matches the
;: workspace. Public work; done once per imported key.
(define (key-modulus-new [ws : (&mut Workspace)] [key : (& core.RsaPublicKey)]) : KeyModulusResult
  (unless
    (core.public-key-state-valid? key)
    (return (ErrKeyModulus (ArithBadClass 0))))
  (let
    [n : i64 (/ (core.modulus-class-bits key) 32)]
    (when
      (!= n (* 2 ws.factor-limbs))
      (return (ErrKeyModulus (ArithWidthMismatch (* 2 ws.factor-limbs) n))))
    (let
      [context : ModulusContext
        (ModulusContext (try (zeroed-storage (* 4 (+ (* 3 n) 1)))) n)]
      (match (unsafe
        (fill-key-context! ws (&mut context) key))
        [(ErrArith error)
          (close-context context)
          (ErrKeyModulus error)]
        [(OkArith)
          (OkKeyModulus
            (KeyModulus
              context
              (core.public-exponent key)
              (core.modulus-octet-width key)))]))))

;: Admit an odd candidate above two into a cleanup-owned context. The check
;: is a masked scan; only its public accept/reject outcome is declassified.
(define (candidate-new [ws : (&mut Workspace)] [p : (& SecretLimbs)]) : CandidateResult
  (let
    [n : i64 ws.factor-limbs]
    (when (!= n p.limbs) (return (ErrCandidate (ArithWidthMismatch n p.limbs))))
    (let
      [source
        (try
          (unsafe
            (read-limbs (& p.value) n)))]
      [three : (Array u32 1) (array (cast 3 : u32))]
      [admitted : u64
        (unsafe
          (bit-and
            (secret.mask-u64 (ld source 0))
            (bit-not
              (less-mask
                source
                n
                (ptr-cast (ptr-addr-of three) : (MutPtr u32))
                1))))]
      (unless (set? admitted) (return (ErrCandidate (ArithInvalidCandidate))))
      (let
        [context : ModulusContext
          (ModulusContext (try (zeroed-storage (* 4 (+ (* 3 n) 1)))) n)]
        (match (unsafe
          (fill-context! ws (&mut context) source))
          [(ErrArith error)
            (close-context context)
            (ErrCandidate error)]
          [(OkArith) (OkCandidate (CandidateModulus context))])))))

;: Unsafe contract boundary: the caller asserts that the candidate passed
;: primality testing and every RSA key relation. Nothing is copied.
(unsafe
  (define (promote-proven-prime [candidate : CandidateModulus]) : PrimeFactor
    (PrimeFactor candidate.context)))

;: Borrow the shared arithmetic context of a candidate.
(define (candidate-context [candidate : (& CandidateModulus)]) : (&
    ModulusContext)
  (& candidate.context))

;: Borrow the shared arithmetic context of a proven factor.
(define (prime-context [prime : (& PrimeFactor)]) : (& ModulusContext)
  (& prime.context))

;: Check a factor-width operand and its distinctness from `out`.
(define (check-operand
  [f : Frame]
  [out : (& SecretLimbs)]
  [operand : (& SecretLimbs)]) : ArithStatus
  (try (require-width f.n operand.limbs))
  (require-distinct out operand))

;: out = a*b mod m for a, b below m.
(define (mod-mul!
  [ws : (&mut Workspace)]
  [ctx : (& ModulusContext)]
  [out : (&mut SecretLimbs)]
  [a : (& SecretLimbs)]
  [b : (& SecretLimbs)]) : ArithStatus
  (let
    [f : Frame
      (try
        (unsafe
          (context-frame ws ctx)))]
    (try (require-width f.n out.limbs))
    (try (check-operand f out a))
    (try (check-operand f out b))
    (let
      [o
        (try
          (unsafe
            (write-limbs (&mut out.value) f.n)))]
      [x
        (try
          (unsafe
            (read-limbs (& a.value) f.n)))]
      [y
        (try
          (unsafe
            (read-limbs (& b.value) f.n)))]
      (try
        (require
          (unsafe
            (bit-and (less-mask x f.n f.m f.n) (less-mask y f.n f.m f.n)))))
      (unsafe
        (mont-mul! (slot f slot-tmp) x y f.m f.n0 (slot f slot-t) f.n)
        (mont-mul! o (slot f slot-tmp) f.rr f.m f.n0 (slot f slot-t) f.n)
        (finish! f))
      (OkArith))))

;: out = a - b mod m for a, b below m.
(define (mod-sub!
  [ws : (&mut Workspace)]
  [ctx : (& ModulusContext)]
  [out : (&mut SecretLimbs)]
  [a : (& SecretLimbs)]
  [b : (& SecretLimbs)]) : ArithStatus
  (let
    [f : Frame
      (try
        (unsafe
          (context-frame ws ctx)))]
    (try (require-width f.n out.limbs))
    (try (check-operand f out a))
    (try (check-operand f out b))
    (let
      [o
        (try
          (unsafe
            (write-limbs (&mut out.value) f.n)))]
      [x
        (try
          (unsafe
            (read-limbs (& a.value) f.n)))]
      [y
        (try
          (unsafe
            (read-limbs (& b.value) f.n)))]
      (try
        (require
          (unsafe
            (bit-and (less-mask x f.n f.m f.n) (less-mask y f.n f.m f.n)))))
      (unsafe
        (mod-sub-raw! o x y f.m f.n)
        (finish! f))
      (OkArith))))

;: out = base^e mod m, converting in once and out once.
(unsafe
  (define (exp-into!
    [o : (MutPtr u32)]
    [x : (MutPtr u32)]
    [e : (MutPtr u32)]
    [en : i64]
    [f : Frame]) : unit
    (unsafe
      (mont-mul! (slot f slot-base) x f.rr f.m f.n0 (slot f slot-t) f.n)
      (mont-exp! (slot f slot-acc) (slot f slot-base) e en f)
      (from-mont! o (slot f slot-acc) f))))

;: out = base^exponent mod m over all 32*limbs bits of a padded secret
;: exponent of any public width; base is below m.
(define (mod-exp!
  [ws : (&mut Workspace)]
  [ctx : (& ModulusContext)]
  [out : (&mut SecretLimbs)]
  [base : (& SecretLimbs)]
  [exponent : (& SecretLimbs)]) : ArithStatus
  (let
    [f : Frame
      (try
        (unsafe
          (context-frame ws ctx)))]
    (try (require-width f.n out.limbs))
    (try (check-operand f out base))
    (try (require-distinct out exponent))
    (let
      [o
        (try
          (unsafe
            (write-limbs (&mut out.value) f.n)))]
      [x
        (try
          (unsafe
            (read-limbs (& base.value) f.n)))]
      [e
        (try
          (unsafe
            (read-limbs (& exponent.value) exponent.limbs)))]
      (try
        (require
          (unsafe
            (less-mask x f.n f.m f.n))))
      (unsafe
        (exp-into! o x e exponent.limbs f)
        (finish! f))
      (OkArith))))

;: out = base^e mod m for a public exponent below 2^32, over all 32 bits.
(define (mod-exp-u32!
  [ws : (&mut Workspace)]
  [ctx : (& ModulusContext)]
  [out : (&mut SecretLimbs)]
  [base : (& SecretLimbs)]
  [e : u64]) : ArithStatus
  (when (> e limb-mask) (return (ErrArith (ArithBadExponent))))
  (let
    [f : Frame
      (try
        (unsafe
          (context-frame ws ctx)))]
    (try (require-width f.n out.limbs))
    (try (check-operand f out base))
    (let
      [o
        (try
          (unsafe
            (write-limbs (&mut out.value) f.n)))]
      [x
        (try
          (unsafe
            (read-limbs (& base.value) f.n)))]
      (try
        (require
          (unsafe
            (less-mask x f.n f.m f.n))))
      (unsafe
        (set-small! (slot f slot-aux) 1 e)
        (exp-into! o x (slot f slot-aux) 1 f)
        (finish! f))
      (OkArith))))

;: out = x mod m for x of any public width, such as a q-domain residue, a
;: modulus-width representative or a wide class+256-bit draw.
(define (reduce!
  [ws : (&mut Workspace)]
  [ctx : (& ModulusContext)]
  [out : (&mut SecretLimbs)]
  [x : (& SecretLimbs)]) : ArithStatus
  (let
    [f : Frame
      (try
        (unsafe
          (context-frame ws ctx)))]
    (try (require-width f.n out.limbs))
    (try (require-distinct out x))
    (let
      [o
        (try
          (unsafe
            (write-limbs (&mut out.value) f.n)))]
      [y
        (try
          (unsafe
            (read-limbs (& x.value) x.limbs)))]
      (unsafe
        (reduce-raw! o y x.limbs f.m (slot f slot-tmp) f.n)
        (finish! f))
      (OkArith))))

;: out = x mod modulus for any nonzero modulus, odd or even, such as p-1.
(define (limbs-reduce!
  [ws : (&mut Workspace)]
  [out : (&mut SecretLimbs)]
  [x : (& SecretLimbs)]
  [modulus : (& SecretLimbs)]) : ArithStatus
  (let
    [base : Frame
      (try
        (unsafe
          (workspace-frame ws)))]
    [n : i64 modulus.limbs]
    (try (require-width n out.limbs))
    (when (> n base.slot) (return (ErrArith (ArithWidthMismatch base.slot n))))
    (try (require-distinct out x))
    (try (require-distinct out modulus))
    (let
      [o
        (try
          (unsafe
            (write-limbs (&mut out.value) n)))]
      [y
        (try
          (unsafe
            (read-limbs (& x.value) x.limbs)))]
      [m
        (try
          (unsafe
            (read-limbs (& modulus.value) n)))]
      (try
        (require
          (bit-not
            (unsafe
              (zero-mask m n)))))
      (unsafe
        (reduce-raw! o y x.limbs m (slot base slot-tmp) n)
        (finish! base))
      (OkArith))))

;: One fixed-shape Miller-Rabin round over a candidate for a base below it;
;: the caller draws bases from [2, m-2].
;: m-1 = 2^s*d is split by 32n-1 masked shifts, d is a full-width padded
;: exponent, and all 32n-1 possible squarings run with masked accumulation.
(define (probable-prime-round
  [ws : (&mut Workspace)]
  [candidate : (& CandidateModulus)]
  [base : (& SecretLimbs)]) : ProbeResult
  (let
    [f : Frame
      (try
        (unsafe
          (context-frame ws (& candidate.context))))]
    (try (require-width f.n base.limbs))
    (let
      [x
        (try
          (unsafe
            (read-limbs (& base.value) f.n)))]
      [n : i64 f.n]
      (try
        (require
          (unsafe
            (less-mask x n f.m n))))
      (unsafe
        (let
          [t : (MutPtr u32) (slot f slot-t)]
          [tmp : (MutPtr u32) (slot f slot-tmp)]
          [acc : (MutPtr u32) (slot f slot-acc)]
          [d : (MutPtr u32) (slot f slot-aux)]
          [minus-one : (MutPtr u32) (slot f slot-n)]
          [twos : u64 0]
          [active : u64 (bit-not (cast 0 : u64))]
          (copy! d f.m n)
          (st! d 0 (bit-and (ld d 0) (cast 4294967294 : u64)))
          (for [_ (iterator.range 0 (- (* 32 n) 1))]
            (let
              [shift : u64
                (bit-and active (secret.mask-u64 (bit-xor (ld d 0) 1)))]
              (for [i (iterator.range 0 n)]
                (st! tmp i (bit-or (shr (ld d i) 1) (shl (ldz d (+ i 1) n) 31))))
              (select-limbs! shift d tmp d n)
              (set! twos (+ twos (bit-and shift 1)))
              (set! active shift)))
          (mont-mul! (slot f slot-base) x f.rr f.m f.n0 t n)
          (mont-exp! acc (slot f slot-base) d n f)
          (let
            [_ : u64 (sub-limbs! minus-one f.m f.one n)]
            [probable : u64
              (bit-not
                (bit-and
                  (difference-mask acc n f.one n)
                  (difference-mask acc n minus-one n)))]
            (for [r (iterator.range 1 (- (* 32 n) 1))]
              (mont-mul! acc acc acc f.m f.n0 t n)
              (set!
                probable
                (bit-or
                  probable
                  (bit-and
                    (secret.mask-u64 (shr (- (cast r : u64) twos) 63))
                    (bit-not (difference-mask acc n minus-one n))))))
            (finish! f)
            (OkProbe (set? probable))))))))

;: out = r^(p-2) mod p, the inverse of a nonzero r below a proven prime p.
(define (fermat-invert!
  [ws : (&mut Workspace)]
  [prime : (& PrimeFactor)]
  [out : (&mut SecretLimbs)]
  [r : (& SecretLimbs)]) : ArithStatus
  (let
    [f : Frame
      (try
        (unsafe
          (context-frame ws (& prime.context))))]
    (try (require-width f.n out.limbs))
    (try (check-operand f out r))
    (let
      [o
        (try
          (unsafe
            (write-limbs (&mut out.value) f.n)))]
      [x
        (try
          (unsafe
            (read-limbs (& r.value) f.n)))]
      (try
        (require
          (unsafe
            (bit-and (less-mask x f.n f.m f.n) (bit-not (zero-mask x f.n))))))
      (unsafe
        (let
          [e : (MutPtr u32) (slot f slot-n)]
          (set-small! e f.n 2)
          (let
            [_ : u64 (sub-limbs! e f.m e f.n)]
            (exp-into! o x e f.n f)
            (finish! f))))
      (OkArith))))

;: RFC 8017 h = (s1 - s2) * qInv mod p. s1 and qInv are below p; s2 may be
;: any width and is reduced into the p domain first.
(define (crt-h!
  [ws : (&mut Workspace)]
  [prime : (& PrimeFactor)]
  [out : (&mut SecretLimbs)]
  [s1 : (& SecretLimbs)]
  [s2 : (& SecretLimbs)]
  [q-inverse : (& SecretLimbs)]) : ArithStatus
  (let
    [f : Frame
      (try
        (unsafe
          (context-frame ws (& prime.context))))]
    (try (require-width f.n out.limbs))
    (try (check-operand f out s1))
    (try (check-operand f out q-inverse))
    (try (require-distinct out s2))
    (let
      [o
        (try
          (unsafe
            (write-limbs (&mut out.value) f.n)))]
      [a
        (try
          (unsafe
            (read-limbs (& s1.value) f.n)))]
      [b
        (try
          (unsafe
            (read-limbs (& s2.value) s2.limbs)))]
      [c
        (try
          (unsafe
            (read-limbs (& q-inverse.value) f.n)))]
      (try
        (require
          (unsafe
            (bit-and (less-mask a f.n f.m f.n) (less-mask c f.n f.m f.n)))))
      (unsafe
        (let
          [reduced : (MutPtr u32) (slot f slot-aux)]
          [difference : (MutPtr u32) (slot f slot-n)]
          (reduce-raw! reduced b s2.limbs f.m (slot f slot-tmp) f.n)
          (mod-sub-raw! difference a reduced f.m f.n)
          (mont-mul!
            (slot f slot-acc)
            difference
            c
            f.m
            f.n0
            (slot f slot-t)
            f.n)
          (mont-mul! o (slot f slot-acc) f.rr f.m f.n0 (slot f slot-t) f.n)
          (finish! f)))
      (OkArith))))

;: RFC 8017 s = s2 + q*h at full modulus width with a fixed product and
;: carry chain, then a masked check that no carry escaped and s < n.
;: Failure zeroes `out`.
(define (crt-recombine!
  [ws : (&mut Workspace)]
  [modulus : (& KeyModulus)]
  [out : (&mut SecretLimbs)]
  [q : (& SecretLimbs)]
  [h : (& SecretLimbs)]
  [s2 : (& SecretLimbs)]) : ArithStatus
  (let
    [factor : i64 ws.factor-limbs]
    (try (require-width (* 2 factor) out.limbs))
    (try (require-width factor q.limbs))
    (try (require-width factor h.limbs))
    (try (require-width factor s2.limbs))
    (try (require-distinct out q))
    (try (require-distinct out h))
    (try (require-distinct out s2))
    (let
      [o
        (try
          (unsafe
            (write-limbs (&mut out.value) (* 2 factor))))]
      [a
        (try
          (unsafe
            (read-limbs (& q.value) factor)))]
      [b
        (try
          (unsafe
            (read-limbs (& h.value) factor)))]
      [c
        (try
          (unsafe
            (read-limbs (& s2.value) factor)))]
      [f : Frame
        (try
          (unsafe
            (key-frame ws modulus)))]
      [n : i64 f.n]
      (unsafe
        (set-small! o n 0)
        (for [i (iterator.range 0 factor)]
          (let
            [multiplier : u64 (ld a i)]
            [carry : u64 0]
            (for [j (iterator.range 0 factor)]
              (let
                [sum : u64 (+ (+ (ld o (+ i j)) (* multiplier (ld b j))) carry)]
                (st! o (+ i j) sum)
                (set! carry (shr sum 32))))
            (st! o (+ i factor) carry)))
        (let
          [carry : u64 0]
          (for [i (iterator.range 0 n)]
            (let
              [sum : u64 (+ (+ (ld o i) (ldz c i factor)) carry)]
              (st! o i sum)
              (set! carry (shr sum 32))))
          (let
            [valid : u64
              (bit-and
                (bit-not (secret.nonzero-mask-u64 carry))
                (less-mask o n f.m n))]
            (set-small! (slot f slot-tmp) n 0)
            (select-limbs! valid o o (slot f slot-tmp) n)
            (finish! f)
            (require valid)))))))

;: Fault-check an unreleased CRT candidate s against representative m with
;: the key's cached public (n, e) context: s^e mod n is computed by fixed-shape Montgomery
;: arithmetic over all 32 public exponent bits and compared with m in fixed
;: work, together with s < n and m < n. Only a passing s is released, as
;: exactly the modulus octet width.
(define (release-verified
  [ws : (&mut Workspace)]
  [modulus : (& KeyModulus)]
  [s : (& SecretLimbs)]
  [m : (& SecretLimbs)]) : ReleaseResult
  (let
    [n : i64 (* 2 ws.factor-limbs)]
    (try (require-width n s.limbs))
    (try (require-width n m.limbs))
    (let
      [x
        (try
          (unsafe
            (read-limbs (& s.value) n)))]
      [y
        (try
          (unsafe
            (read-limbs (& m.value) n)))]
      [f : Frame
        (try
          (unsafe
            (key-frame ws modulus)))]
      [pass : u64
        (unsafe
          (let
            [e : (MutPtr u32) (slot f slot-aux)]
            [result : (MutPtr u32) (slot f slot-base)]
            (set-small! e 1 modulus.exponent)
            (exp-into! result x e 1 f)
            (bit-and
              (bit-and (less-mask x n f.m n) (less-mask y n f.m n))
              (bit-not
                (secret.nonzero-mask-u64
                  (secret.difference-bits
                    (ptr-cast result : (Ptr u8))
                    (ptr-cast y : (Ptr u8))
                    (* 4 n)))))))]
      (unsafe
        (finish! f))
      (unless (set? pass) (return (ErrRelease (ArithFault))))
      (let
        [width : i64 modulus.octets]
        [encoded : buf.ByteBuf (buf.with-capacity width)]
        (for [i (iterator.range 0 width)]
          (let
            [from-end : i64 (- (- width 1) i)]
            (set!
              encoded
              (buf.push
                encoded
                (cast
                  (bit-and
                    (unsafe
                      (shr (ld x (/ from-end 4)) (* 8 (% from-end 4))))
                    255)
                  : u8)))))
        (OkRelease encoded)))))

(cfg test (import stdlib.io))

(cfg
  test
  (define (hex-digit [c : u8]) : u8
    (if (< c (cast 58 : u8))
      (- c (cast 48 : u8))
      (- c (cast 87 : u8)))))

(cfg
  test
  (define (hex-bytes [text : (& source str)]) : buf.ByteBuf
    (let
      [view (buf.str-as-bytes text)]
      [count : i64 (/ (buf.bytes-length view) 2)]
      [out : buf.ByteBuf (buf.with-capacity count)]
      (for [i (iterator.range 0 count)]
        (set!
          out
          (buf.push
            out
            (bit-or
              (shl (hex-digit (buf.bytes-ref view (* 2 i))) 4)
              (hex-digit (buf.bytes-ref view (+ (* 2 i) 1)))))))
      out)))

(cfg
  test
  (define (class-of [bits : i64]) : RsaArithClass
    (match (class-for-bits bits)
      [(OkClass class) class]
      [(ErrClass _) (io.panic "class")])))

(cfg
  test
  (define (raw-limbs
    [class : RsaArithClass]
    [width : LimbWidth]
    [raw : (& buf.ByteBuf)]) : SecretLimbs
    (match (limbs-from-public-be class width (buf.as-bytes raw))
      [(OkLimbs value) value]
      [(ErrLimbs _) (io.panic "limbs")])))

(cfg
  test
  (define (limbs-of
    [class : RsaArithClass]
    [width : LimbWidth]
    [text : (& str)]) : SecretLimbs
    (let
      [raw : buf.ByteBuf (hex-bytes text)]
      (raw-limbs class width (& raw)))))

(cfg
  test
  (define (ones-of [class : RsaArithClass] [width : LimbWidth]) : SecretLimbs
    (let
      [raw : buf.ByteBuf (buf.with-capacity 0)]
      (for [_ (iterator.range 0 (* 4 (width-limbs class width)))]
        (set! raw (buf.push raw (cast 255 : u8))))
      (raw-limbs class width (& raw)))))

(cfg
  test
  (define (zero-of [class : RsaArithClass] [width : LimbWidth]) : SecretLimbs
    (match (limbs-new class width)
      [(OkLimbs value) value]
      [(ErrLimbs _) (io.panic "zero")])))

(cfg
  test
  (define (error-code [error : RsaArithError]) : i64
    (match error
      [(ArithStorage _) 1]
      [(ArithBadClass _) 2]
      [(ArithWidthMismatch _ _) 3]
      [(ArithBadExponent) 4]
      [(ArithAlias) 5]
      [(ArithInvalidCandidate) 6]
      [(ArithInvariant) 7]
      [(ArithFault) 8])))

(cfg
  test
  (define (status-code [status : ArithStatus]) : i64
    (match status
      [(OkArith) 0]
      [(ErrArith error) (error-code error)])))

(cfg
  test
  (define (ok? [status : ArithStatus]) : bool
    (= (status-code status) 0)))

(cfg
  test
  (define (small-of [class : RsaArithClass] [width : LimbWidth] [value : u64]) : SecretLimbs
    (let
      [result : SecretLimbs (zero-of class width)]
      (test.assert-true
        (ok? (limbs-set-small! (&mut result) value))
        "set small")
      result)))

(cfg
  test
  (define (same? [a : (& SecretLimbs)] [b : (& SecretLimbs)]) : bool
    (match (limbs-equal-mask a b)
      [(OkMask mask) (set? mask)]
      [(ErrMask _) false])))

(cfg
  test
  (define (workspace-of [class : RsaArithClass]) : Workspace
    (match (workspace-new class)
      [(OkWorkspace ws) ws]
      [(ErrWorkspace _) (io.panic "workspace")])))

(cfg
  test
  (define (candidate-of [ws : (&mut Workspace)] [p : (& SecretLimbs)]) : CandidateModulus
    (match (candidate-new ws p)
      [(OkCandidate candidate) candidate]
      [(ErrCandidate _) (io.panic "candidate")])))

(cfg
  test
  (define (key-modulus-of [ws : (&mut Workspace)] [key : (& core.RsaPublicKey)]) : KeyModulus
    (match (key-modulus-new ws key)
      [(OkKeyModulus modulus) modulus]
      [(ErrKeyModulus _) (io.panic "key modulus")])))

(cfg
  test
  (define (prime-of [ws : (&mut Workspace)] [p : (& SecretLimbs)]) : PrimeFactor
    (unsafe
      (promote-proven-prime (candidate-of ws p)))))

(cfg
  test
  (define (handle-zero? [handle : secret.SecretHandle] [bytes : i64]) : bool
    (let
      [data : (MutPtr u8)
        (unsafe
          (secret.storage-data handle.storage))]
      [bits : u8 (cast 0 : u8)]
      (for [i (iterator.range 0 bytes)]
        (set!
          bits
          (bit-or
            bits
            (unsafe
              (ptr-read (ptr-offset data i))))))
      (= bits (cast 0 : u8)))))

(cfg
  test
  (define (workspace-wiped? [ws : (& Workspace)]) : bool
    (let
      [bytes : i64 (* 4 (* slot-count (+ (* 2 ws.factor-limbs) 2)))]
      (match (unsafe
        (secret.bytes-read-pointer (& ws.value) 0 bytes))
        [(SecretReadErr _) false]
        [(SecretReadOk data)
          (let
            [bits : u8 (cast 0 : u8)]
            (for [i (iterator.range 0 bytes)]
              (set!
                bits
                (bit-or
                  bits
                  (unsafe
                    (ptr-read (ptr-offset data i))))))
            (= bits (cast 0 : u8)))]))))

;: Montgomery multiplies spent by one exponentiation, which must succeed.
(cfg
  test
  (define (exp-count
    [ws : (&mut Workspace)]
    [ctx : (& ModulusContext)]
    [out : (&mut SecretLimbs)]
    [base : (& SecretLimbs)]
    [exponent : (& SecretLimbs)]) : i64
    (set! mont-mul-count 0)
    (test.assert-true (ok? (mod-exp! ws ctx out base exponent)) "exp status")
    mont-mul-count))

;: Multiplication, exponentiation by 0, 1, dense and maximum padded
;: exponents, and Fermat inversion modulo one factor-size prime, with equal
;: Montgomery operation counts for every exponent of the class.
(cfg
  test
  (define (factor-kat
    [bits : i64]
    [p-hex : (& str)]
    [a-hex : (& str)]
    [b-hex : (& str)]
    [ab-hex : (& str)]
    [dense-hex : (& str)]
    [a-dense-hex : (& str)]
    [a-max-hex : (& str)]
    [a-inv-hex : (& str)]) : unit
    (let
      [class : RsaArithClass (class-of bits)]
      (with
        ([ws (workspace-of class) close-workspace]
          [p (limbs-of class (FactorWidth) p-hex) close-limbs]
          [a (limbs-of class (FactorWidth) a-hex) close-limbs]
          [b (limbs-of class (FactorWidth) b-hex) close-limbs]
          [ab (limbs-of class (FactorWidth) ab-hex) close-limbs]
          [dense (limbs-of class (FactorWidth) dense-hex) close-limbs]
          [a-dense (limbs-of class (FactorWidth) a-dense-hex) close-limbs]
          [a-max (limbs-of class (FactorWidth) a-max-hex) close-limbs]
          [a-inv (limbs-of class (FactorWidth) a-inv-hex) close-limbs]
          [zero (zero-of class (FactorWidth)) close-limbs]
          [one (small-of class (FactorWidth) 1) close-limbs]
          [ones (ones-of class (FactorWidth)) close-limbs]
          [out (zero-of class (FactorWidth)) close-limbs])
        (with
          ([prime (prime-of (&mut ws) (& p)) close-prime])
          (let
            [ctx (prime-context (& prime))]
            (test.assert-true
              (ok? (mod-mul! (&mut ws) ctx (&mut out) (& a) (& b)))
              "mod-mul status")
            (test.assert-true (same? (& out) (& ab)) "a*b mod p")
            (test.assert-true
              (workspace-wiped? (& ws))
              "workspace wiped after mul")
            (let
              [count-zero : i64
                (exp-count (&mut ws) ctx (&mut out) (& a) (& zero))]
              (test.assert-true (same? (& out) (& one)) "a^0")
              (test.assert-i64-eq
                count-zero
                (+ (* 64 (width-limbs class (FactorWidth))) 2)
                "two Montgomery products per exponent bit plus conversions")
              (test.assert-i64-eq
                (exp-count (&mut ws) ctx (&mut out) (& a) (& one))
                count-zero
                "exponent 1 work")
              (test.assert-true (same? (& out) (& a)) "a^1")
              (test.assert-i64-eq
                (exp-count (&mut ws) ctx (&mut out) (& a) (& dense))
                count-zero
                "dense exponent work")
              (test.assert-true (same? (& out) (& a-dense)) "a^dense")
              (test.assert-i64-eq
                (exp-count (&mut ws) ctx (&mut out) (& a) (& ones))
                count-zero
                "maximum exponent work")
              (test.assert-true (same? (& out) (& a-max)) "a^max")
              (test.assert-true
                (workspace-wiped? (& ws))
                "workspace wiped after exp")
              (set! mont-mul-count 0)
              (test.assert-true
                (ok? (fermat-invert! (&mut ws) (& prime) (&mut out) (& a)))
                "fermat status")
              (test.assert-true (same? (& out) (& a-inv)) "a^(p-2)")
              (let
                [count-a : i64 mont-mul-count]
                (set! mont-mul-count 0)
                (test.assert-true
                  (ok? (fermat-invert! (&mut ws) (& prime) (&mut out) (& b)))
                  "fermat status b")
                (test.assert-i64-eq mont-mul-count count-a "fermat work")
                (test.assert-i64-eq
                  (status-code
                    (fermat-invert! (&mut ws) (& prime) (&mut out) (& zero)))
                  7
                  "zero has no inverse")))))))))

(cfg
  test
  (define kat-f1024-p : String
    "cc4f2e48df36c55cd3c8d9d5c3c8a0de69d54d1d9710234386203bde5f61a14701dbc76789e8ff772f37ae642cbeb6609373fe72eacbacbb3b9f6b8f3ae240f8f90175b58cf4bd06e6456991d5562b1ebdfd99d7d162fffe943fff3b6e91f6b11b10328011548ca7c4529eac046258756c9faf9e5ba85f6c033942d283cb52a1"))
(cfg
  test
  (define kat-f1024-a : String
    "b9154b314276bc1a469f2c9a4623a8e77c7017c3b1e5bdf2c93d7a65a4ce360adfff7276df85d3baa591a05843ac0b43c830c2bfed9d80857a715265ed7b9e6487f1f34ea58fb19538652d4ce584a7b66252a0d23c4f222d90841a60d11215995f832a1a8ce082607c8fba9af2d24e8ff58553cb04f82aa738c49ce79733bb6f"))
(cfg
  test
  (define kat-f1024-b : String
    "41597d0429623c2e118ba763b2d649d38d03d6ba6b1188ddaeb1e260c26268a87e9f986c586e013f1f50f8ce67e0db01d35dc785fbeb8d665a74c98cc32952a9edb6f128e8e936beb40c5aed9cc1e5a4f04840f4f935383201a971a793b37c3486cc4bd7ea42112291159b7c4e32aa0ada3dd531a75cf17aa879052be5751ebe"))
(cfg
  test
  (define kat-f1024-ab : String
    "10bf6cb8d5deebad04ade286536b420e28fbcdc9d465a087d7531589ff1a1ac6d4643d8254a7348604357cdc81bb95b1d2db1c40faee1cbf0d083acac30d90c63c62acbd7cfbc468898a6d5c2f365a1e36a0bd718cff91853c629ec92316ee9e92a9ab6a43490b53f269c2a41c1de9e34f28b864b920df44a8e23d756c424ec3"))
(cfg
  test
  (define kat-f1024-dense : String
    "99272cba0adb0198a9f58c91bcdbfe73c3769bbd4d8b1b3c61f4aa61013c8c5be962640134b87f79a5189c2b4405875a5a6f1a0a84ea9a6dba887fb7c4575248e1e61d8b10630f652f117b38c36ba9b075a71decc613af49fcc067bdd8562d199567a7106169ea60feca1a05d1149e91f1c3c9c82c79d1602151ed2137d74c75"))
(cfg
  test
  (define kat-f1024-a-dense : String
    "61a048a87c7b3b10c2203c22e89291c80be19330e9a9bfd246cfe819711be3037ce659f5928f00973404f65d9234e2fe348b21ff021a1c87d1e285a03d750237c6416f61e74e8061a09ae7a4c04f1df0275edd2044372e9ea5776515b8afc2264586fd3ad34f69c3c008075bd4d74e4ccf6ef3f10284c14133874834a22645a3"))
(cfg
  test
  (define kat-f1024-sparse : String
    "2000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000020000000000000000005"))
(cfg
  test
  (define kat-f1024-a-sparse : String
    "5637ca3450b1797ce49b98bb769689692b4799c7c8665253f3d0c0d141c7b161ad8e9376e7ee8915e24781dbaad3df8db9a8d449f8cf361831a7192bda17e1cfcc05781aaa16d4fc34d2b392451430b2cfd11c5eb6a57a52b633b521169df73e945eb92df247607408496e5b1b7226237434fbc49ceb4bc9fca58b99bfa9a0b4"))
(cfg
  test
  (define kat-f1024-a-max : String
    "cc080ec08ca6c86a3e7f31f56acdb00ce8545ff5edf0ab7577fccda9eda4c3f16239117e3d1d1d1c7a52d9a8fc303488d01dd7c26e5acc356653a079b3cd92242e1ddde0d46138bda9ba187b5a71ff2cfe5b824f01c021f5d286da7085118f38a5f500c75312c0293a47d0afcf5933da7ab1aa1b95b35d41353f51e43d753249"))
(cfg
  test
  (define kat-f1024-a-inv : String
    "a892d9b9c3a4d98f144d4b9fc4f7f584a63df56f5069edb54a6e02f4d572c4ab9b7e8ee873093b58a08bf0e005db6f2bb6d515f57b604202d58f28bf34ee22637d967d7da135d181562659314359f66a1f264142cae8bf5eac54298451308b56ca6891cddda196bb87bffb521bec469d5c165caff040c2f46c99ddcb7e01b83c"))
(cfg
  test
  (define kat-f1024-wide : String
    "4d2caa1fad63c036b7e798d5edf619cc80c411fdbaee8a245e31ffb18525a2f7dd6e6b6a09e1638826340b3709f08257f26be81d308ba2e936a0ea49d9d53d85c6fd8df9ba7b3d1defde3d555c7e8c50f85f44ca31d57e95c668a70afd300b11b3fde794f003cf87a6d6c547629c51e745129d9cb2c67ec3fbe9f8d5776f0b168e4e36c6b14cd852ed5fd2299ac389f71503a35131f6aa4e1fd96683ee15a5cb58b8718bb031f12fa70c1d872f6c75235206eae512fcaf5aaff3adad576f0fae3afbabddc6d92b2c1322c7eb776d407aac0512dc5a3cafa311bdbbc62c9fdc4f841485b37e79de6b4b0a2b72f1217061f39deb94818a91bbe5ec0f84fca51dc6377da0d3e5ec22e89f5cb98304d6aa4e4f4b96f4887de398f209d2e2754eac68"))
(cfg
  test
  (define kat-f1024-wide-p : String
    "1234e749e4205421ac0af91264cdfeec1b7274a48b66b29939b13747633049dabeb356f5519bfcc718c23e5d6dd40ed1675cfbdcec08d42bbbd1f71dbdd89bc188c3a6cddcc221dcc6a0f5293630b131b65609d7912ae35f2db204c5774012332a774819dff04498d5d683a22de7df4550351b11bbbd10eb7cd4631577c79f3f"))
(cfg
  test
  (define kat-f1024-ones-p : String
    "07536cfe5d96f83200fd57b640d8c69e93abf41b2ac5920a14b6203b98bf52676c563455db56b62582961222ddb3c16b15f69752a2c6be77b001d7b60893f2c5a06b3ab75141593efeb5cf54445c3a087d0567568ce215e25c11dd8509946724ebd1ac8a95b89dec919708169b94c0b6d3a168dc7470e934b2f02c17351aa2f3"))
(cfg
  test
  (define kat-f1024-near : String
    "fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff8ac9301a26907cdff02a849bf2739616c540be4d53a6df5eb49dfc46740ad9893a9cbaa24a949da7d69eddd224c3e94ea0968ad5d3941884ffe2849f76c0d3a5f94c548aebea6c1014a30abbba3c5f782fa98a9731dea1da3ee227af66b98db142e53756a4762136e68f7e9646b3f492c5e97238b8f16cb4d0fd3e8cae55d0b"))
(cfg
  test
  (define kat-f1024-near-p : String
    "cc4f2e48df36c55cd3c8d9d5c3c8a0de69d54d1d9710234386203bde5f61a14701dbc76789e8ff772f37ae642cbeb6609373fe72eacbacbb3b9f6b8f3ae240f8f90175b58cf4bd06e6456991d5562b1ebdfd99d7d162fffe943fff3b6e91f6b11b10328011548ca7c4529eac046258756c9faf9e5ba85f6c033942d283cb52a0"))
(cfg
  test
  (define kat-f1536-p : String
    "03e7fd6c83adbc6d7b6c696ff081804910fa0a80f73d4b0e6aeda60a18af576f2aea50083c77c0ee24509f3fc86b7255b5f56d7380c7a6498958d02ceeaff9b8dfcb7727c25877d0214289aba9a6fc33a42d88842c623f278e944cde1991411bdcefc2c84332a1d2e5a8ef76ce4bb56c494ea37a6d09ec87f93ab3dddc9925014755fda0c90103a15607ae34b7a4440ce4b7798795db5933a6d1c28aca31ba33309c2aded0485878219f604e071c54aa6d71e4b131fa5e7c84b7326093bb566f"))
(cfg
  test
  (define kat-f1536-a : String
    "018d1e57a4a108700dba405d38a058edfde5e7f46de883b65d06884e32df141c89bc16f607d0f6527ab569624cd3a5d2b649e985f00d8b86744ecdb4fd1ad8871eac7121e07a31a5e31358a3118d51abc3d9e18eeb02bf07daa0de23e6423f98124b26b34e147399d6287bcee5d2704592311ebbaa8e786b8f4d7ea8e7db1aeabc7b0502659111ec08d2a2ad6c39da00feebfed635c68721e536f13fcdfc8936d99b135bf890c21010fb32336d19b797130163bd9182d6e2f32a79ea3de1eeb7"))
(cfg
  test
  (define kat-f1536-b : String
    "00ecf9892324defbdeb67a9d742d12020ac5b805274af3e939b0abaf028d4705d6e73429517a9b1b3dc792971bd5b2507f9c09eb3d3c39e407c12ad322d3b6ad583334c5a69cec9e90d2e1cba8ef67a30c7da66dd3be86d23d412421e29bc62fe47d642a2cf2affad8797fcaaa99813870f7e3b6d23ef1c0f28957039d153b35bd26e9c42e7fbd3156d02d93a68102c05871241fb22d499260168acfaa42977cc2965ac194d7ac49f681a239afea214ed8b653c845a2ca28d6ec320138c1511d"))
(cfg
  test
  (define kat-f1536-ab : String
    "022f52c6907b0b7adc0e00d0e1a15e9df485daae42317a4c202eaffaef0e5f6594d3557e06c64dbd4fcf642e2a47549160f05afd8220b0e32ee1ef544f43389b365a8733aaef470dc58f0b6896a87ab07d2775d976d963ccd5f935a23bd61203c00509d05167075ca894fd8af9c34676fdf4c725022a24508bb87f87b865276cd9eeade22fc0e02f2715ab8e29889690826fdb2382ffecdf2c059e4b6f14a49e11709424d6518b903ee36c4c299f46c995d9214b88157e8e2a3dcede8d28d92f"))
(cfg
  test
  (define kat-f1536-dense : String
    "96e3ce16ba6f108de59ed480903f3db8c76f71d86515afa93f88ccb81978ce960868c8e99bad2cf4a0adaeba4b6c05c779a7e8e8de642838aa88cae5173e12158af5d0f9beeeb7b1c5ff9dc568cad091001fa8d495face2b16b1d4c3bb6c7d6a07afba7029b6dd25d860868d06e6cd613c3aad6656b4857796e0cd0007d7062482f5018e57b9eed0cb48d9d8f405ef232ab6a65524fa0427bf91ef7e9143d0333f95a916808a3afa0f104c09a17fd03ea9183255a95d6109133335d42cd07334"))
(cfg
  test
  (define kat-f1536-a-dense : String
    "03971ffe7d4ab84684a40bbe79cc337404197a4dadd28d1206972f8682c641e232a4b8d5f7b80df12fac0241e03d26bcb42d85f329daad8d11c3c9067983cf70722b7b27dceb48ea470b78a50759d0e9a7633be61f1017f7a7a9a961f2a3b67751eaa61d64bf38528ba76c7fbb078d86292749e29983986a0d72ffec50942c92924d7b3c9d57c0d411166c84f707ea8cf810c676b9ad48c663a19fc482843c91f89e8654bf74b1775361503595ad95d91e1b3c370e8a45595b0432ab9e6e5ed5"))
(cfg
  test
  (define kat-f1536-a-max : String
    "022a9cc311f90d5c509d5dfe7dcbdfa11d37073b71328e1186ec8556f88c366cea8196a71564b6f07f47f1125e6cd66e26984cd889efbffc0dd53670d36b6add8f30e19c7ea8d71a67b122444a0bb3ccd5189304cba3e9023de708ee1788782be8ab747e9d311249b46384272e317dd33977e33900db9ac915bbdd607c789b129fbd895f33858653f77e81dd7874631cfd0bade6b60ae8add9f9bf355f35295c7438b5bc887df8382ac1a3f18b2dce485b61cd1c682aa3d212a95270cfffb1e2"))
(cfg
  test
  (define kat-f1536-a-inv : String
    "03ad5f175768b6918405e07227b4722fcc6124adf3b349d7157af77704eb2234c670880472b8fb10cd3d89ba8358ff7879c48133c5504a333264a007c2f7dfff2b1f7810260f3edb551cd1fb7e4e6fdf794156ef1d81c82b80366c80602d15bf83b9016aad714f2585693326b2495f818aa4f477ce7843bf63f28554f689eda8f1745aad6314083ccb889542018682f5a64d3c9895d1e9108d77bb6c03d0fba496b0cb0872bd9c40d8d155dbf5d5926d28ac1de6a65c7135fc8b88e2f8ea911d"))
(cfg
  test
  (define kat-f2048-p : String
    "fac1423a35251437327136f8885500e349f99e60e837bff64bec63f088dca16ed3efac3656dd1d3ec17526f525e99f66e89fd4b6fbd2a5689b3dd4a418aa6edaac8cabe691c19e62f985ab34e5e389ac59b651e786415ea0dd9a104e96726fc0bbc8652a2984c016e93b2f9e02dcb7550141796c1988a5fa30951cfd9bc391c05f1db5f81012f89754510a00d010ed45eb5c59f8253f3a08afa5606302a8dfef23130c31e0397e3b506e0f9e1d86e4fecff7ecaa3fbadab021fa97b8caef75e97b43f2a44af9427166401bfc13d7087a872a6107efdee6051439a3ed22d334caa9344c89cae1567afc60efc8f472e3e9e294d9e2246453ee32c248390e618f3b"))
(cfg
  test
  (define kat-f2048-a : String
    "1cefee43da59483c7205acb09548ead6d2d86c8cc2623dadc96cc791232728323179f8748a1325aa661d40566c9cfdaff98c91e762870b39ea09e5ae11b2ae970477a87bf63cac734efa96020d073a822e84a54395234915208eea5721fb912bf230b5fbd3a13ecb04178306a9a88bd716dae61c39938e7040b24e3875d3a2c97382c62686c32ebbfcd1f39e6ad3a72db299dff94603c5a3c643226a50dadac33b8c5cdde1cb9318440ebfe44431cfcec24a299a58e182c606a5ccd6391bbe6ca756f73d22323c3ccd00cb6e0fcb28214d838c0e5ce7852d5ece097797914d7579b93d83dca220c9e01fae5a9a9d25ff72e2fc226c06b7b1e2db086e848e057b"))
(cfg
  test
  (define kat-f2048-b : String
    "8499300f3d271764da976a5030e8ed4a116880403cc2e75b7f94019963629bb91ce6d0341b453b821da7209d6a5f691fd92595098ff7df6cb3b4f45c939cd8978a0f239d148c4280f3bb21e8a4beb26bdf0543728e29a550c677a9aef2e5d5f56e74a4a16836b84b64ae5b2998fc1e0ebbc6018b0f2f00067552fbe2d65228c04c0ac75c78b0e0d52858b7a93d9c6d2789cb58d6e34d8971f479f6fb7faadde94e34ee184f7c1c158c4e7c26c9f4ecaa8bb4ad0c04012d38bae50c1f0c10f02a0bab0c0c17321d347284da7ada7babb33ab5d11cab70a048db8fcbc467a1a2b71dcb5646d0ae2f56bd1f4e96fc65fd7449181afc091c3dfc51b0daaef3938be0"))
(cfg
  test
  (define kat-f2048-ab : String
    "02c6ef35c00275d3d9a5c134c70a0ffa8e133553edef47001028faeb89d1a66fbe94b12786ee97e6f33a9eccf28a3b2ff08d9d381937a4ca8e23232cb37527cb1d70e4deb9e7c2027eaae1c0520a3e2b379e92210a5ef734f3a4be5599e43ecd1e985d3252b166485071084a86cf9557242c2766d78ecc4ed66405f865f4e26011fbb9e9e2c4ec250592e494a9b14871bf5056a3ebea5b68bc541a853a032d63d20129ac8ad5ef4aa642186b928b1bec5fb3ffc1d887229c25f1735d307ebb0bcd8c8567aa8683e3b1c8872659803272d2ac6cb641a034b7082c4573ca18e65ddf8fb4b77e03027579ba9bc3cede09a2cdd46938469aa438b3f850075b75a26a"))
(cfg
  test
  (define kat-f2048-dense : String
    "d10f7d60c646316941644702f69136c9765da8409f4f671166baa729346b484ae5a0210c2705b015379a81b10a83b27312059271df23c921c08b60aaf02a9dcf21f9a31fcbf7aab6f4a6731c0a64fc5d25c4d48b9612eabef61ddc941a49b71cd0ca789f1b122d273902576d259334e29334745eb98659df2e5a57cb5c7736453d39b0d9c1a6cb734d6b90ccac635405a75d269b52b07bf53638ed469d7b16ee7c26939d5d4325ba8e3130d1f660f3d9bf74987ba4855f4fdaa66a27d77db329d827b1715ff26c0d36db52f9ab09f38fb9165942c226feabcf0e6dea9ef07cf6e2732d8abd4a32f9e0de7983af6bb4eddcdf43f908121c651728f38431f92b34"))
(cfg
  test
  (define kat-f2048-a-dense : String
    "94f1843d7cac98bde6770eaab48fedf338203d158e45d720b28b7152c303fd2b9aa541d3cf8a4e0199556d7c83e32356e9294af4c78e4cc25021582070a93f7d406bb7456c6a6b802b31b66e4c5d62167577da2cc82c21debd59535029097e868653306769dedbd80b9a1a9e64e1b2650ce889e420a7dff465c90340fbffb364a5cc4aceac8ce21c507355aafefee828a2e48d3112982feca91cd6b29e77f0446ab35a40484fd51416d4b57cdf518fc0f59af031d97c1c7530a35648162d30178aacfd76f822a469931ca4589b14240cb48c3d72a274f71aa852bb16a4c308ff8c0201ef4601ede397f4404a064c4bb45ad797599d6c69c08aaef3822c95f34f"))
(cfg
  test
  (define kat-f2048-a-max : String
    "7f84ea2f58a6accb9c41e225524e4612ad7c475ff206bea582e25555aaa40dd772c013c5ed128b24eb33fccc0aa6b612b21a994296db9569561668c4cf36543169e6029c785347d5a876f256c425e3c8c7321f4a1e707393f1fc1fd9f6443cbe2a295681a7357a121806d8a2a427be5fb5ac596713bb102d14a11db74a16b1a8c1c1550de29726bd704c00b9a2ab029f362c8df0aef5490c6f00d869703093adba7a3ed6cf2e8f45864138b044547901c3bb2908447fc40f0f29bac9e209b971de1c2495cf26ddb5e060f77b2bf329a0ed4aba909853f971a1920a681707bb93a09d247a0c167d7f55bd521189cdc15e477473edd8d10d0459a6215acd978145"))
(cfg
  test
  (define kat-f2048-a-inv : String
    "873ffeaa5ff1f3e8452fbb505a5496ade795dab28dec9f3c3c196e3670cc2569bb68786737f2b6575442ef186eee0ca19a545e4558bb51adca306d349f1425f984b7d2d3c74d543b25fcdec1216e91feb1ea4021d67df28a3d523e4d82d73a21f1ab6f8330dc6e049dea44c645547be299cbe851c321544ae187e6bcbf64fc214e2812db41ab1c24c26700c0d5e9ecd9d6e4bc24a1d051b5fe7c16d26079a57bf2cf34f17c9f424882170988191ce8865750df71ae9b5d336fbd2c45d937e930ffc641096c4746333960bbb13fbb8d248af0f346b03ddb146d266b8c8ebd3026e6d9cf27fd649339ca137110ecb6be496e2e461d739915e58ae3fc688c019cec"))
(cfg
  test
  (define kat-crt-p : String
    "ed3749ac9467442e2e43d810639a1a7e12b43aaa77b2c1ab8e494d8f2f63943e2dfeeb5c3e859a342e95d444890a630448bf67c55aa9abd4f934a26556da50f2b2c1e03b80a34a25be10ab4d3bd42c2048b782666ccebc70a48638c242d9f60d086956770766ac590e3203237dc29a744bd715754a0decf09457d02f27e1c6c5"))
(cfg
  test
  (define kat-crt-q : String
    "9f036a5ba7ecaa8a02bbe06f4a84be02385753105ebc06b70a5e90e17a91d8d4e5a812c28bd11680cfa65ea8abe669cfeef99f46fbb8c5938ff0a0a2c7225a754f8bec264277d82c57420c7598daecd34380d04009268d4cdbec62915be1339ef13f4fa7a1d44c08422b3019e564af0c3af04a08529bd6fb656015e7d6bb62b5"))
(cfg
  test
  (define kat-crt-n : String
    "935880f5dff4e46817620dbf780af1f487b5d28119d80d4c124bae19f72f7437a84852763e5ddef4c0b45ad58b0f693aadd7a419825c61d91819d852a263429f8adccae29a26be8b3b6689b54c06909daad7bad2c2888a9f630beabd67f9fcb94f3bb4c188723dda3917e78b184b624f5377a5828a0d56c91e681f22957b8bc13f23506d8840d97a4c80af907bc3ba3afe22e973b58a31bbc3518d7f24d2a08b365f0e0539f4b0a9c47e863b35e942972a6618feb236d929f92a1c9a115508ee5df7f82a3f1ab7e3f28077d6da6c43d8fac04ed5f0cdd463ddd72fee70db095a80e5a9e88d6643c2f8fbbc9d92963297e843c6eee5d3b51ec279a173809ff349"))
(cfg
  test
  (define kat-crt-dp : String
    "545e5ea0b7e386975a331d0caf30270e01ff020291320db9c39084ba51637c5d2524ce76ef71bb27a60dfa022a2f7c8a1089ab11c12e298444e218842c80d75b8a82740b15b47df1b088e33443fc3179860366a8a138624339f0d70d1893c6f459b285632e49b130b760c846fe3a918e9d4eb13e17099ee4ee0dd1688429c3f5"))
(cfg
  test
  (define kat-crt-dq : String
    "67ac8966b2e89a141b4e35393a63aba2b4eb326c04e82094acbd1546fd6c23ec42c3bf5f7a5b5b89a65939744d878fcb936acb0f33c5b783cb203f0b823c02b063a9bdd1001b35254bcaf366a4bf701319fadd4c32eb20cb50c4214bd694d0dc3b3c6509cd78260e685dd221c02f51f5ee63865140d2fc6ab220e08764b88dd5"))
(cfg
  test
  (define kat-crt-qinv : String
    "0ea3d0784586ed405b76329e66d6232753b6c9a77569b95d698ad27287f0505d8ba981329bb75763a346fea710842a8842ae1a4aab5c1e7ece434f713b174ad252a9f2c578b1af1a7fc172a41eb7db12d16f2d08d4893613dc410507a4898ebac123be17100bfd16ebec309258dad733ed7c16e73091f6961ed5bb91393b8603"))
(cfg
  test
  (define kat-crt-m : String
    "561fa9dba6b7cee650c1cde5ce747ad279adffd07ea7697e653df2b767e3e36a452e7b0bdbdcf2279c70ad9ceeacbec9586db43054b6870e8707dd3d9645b5b76094a4fd7e1d7c78aa20185b2eeb4c84c09da249dfd477756c8781f0784c4dd4c39b3704998d15d661c49b254576a817d2c4f8e8aac2dc3d5a9c069c649e4261ca8eb72df734a14b2a18c355309d5adb9c282fdce1de59cd8ea713e36fe38c0efdaba923574358a2067601b45a15f285841a261c3f9a34a378e215a2a621d8f7d433fb4035fc3ae9385513de0f0d0d85ba7ce89054fcc78096f77e8b536e898104ee9bda15747e8d60c92e22e65b45e8e0dfb85b5974c28c902248cc2174ac45"))
(cfg
  test
  (define kat-crt-s : String
    "5f54183f5db083547f294d22ecede7d61188d737a38c4fa2e051eae94d571187e3396c237d3442b5f70e84af926a50e16b387bc5f70a4315c62f1910a018a7ae3a0fdeda2e4c5c000d411050070d08995f066ff2dfd6f1f9816cfa40a0ed65817f1e56d4b50ba8db50dcfdd676c98609f110cfe35846db2000ac75ec643b11e37fe4fd873fd047e61583b98d3b2959d04d2f822c7a0d4a9b828ab65021f19a5d7b60f8bb8bd48a02feb534d7c519f0e5088a523e16462572f154575045040b2475001350581b1393ec8d5b28a7c7d379bf4114fdbaf618a6c4f60bbf17d350c4ee4080b1db921dd22a5624effc8c0a5091818d29d8e66b2cd046f0825b9d40bc"))
(cfg
  test
  (define kat-crt-composite : String
    "c0da9af1468fbfd66187f62da6d25a81fa2ef34adbb6a88d4cb4fdeacf8ba92cbdaef1bd56c27e1eec398a7c6badfbd12df40f19b6fe602f9b8b4017ade5c7bc6fc565e5c60873f8b8340b3eb8bb2051535205b54b5be7bd0f3ee4c0f285c1c7e3a120e782a28c3d3250837b5b2ef82e40d1d8e857ab5667d494aa382db1f6bb"))
(cfg
  test
  (define kat-crt-carmichael : String
    "0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000231"))

(test
  crypto-rsa-arith-factor-1024
  (factor-kat
    2048
    (& kat-f1024-p)
    (& kat-f1024-a)
    (& kat-f1024-b)
    (& kat-f1024-ab)
    (& kat-f1024-dense)
    (& kat-f1024-a-dense)
    (& kat-f1024-a-max)
    (& kat-f1024-a-inv)))

(test
  crypto-rsa-arith-factor-1536
  (factor-kat
    3072
    (& kat-f1536-p)
    (& kat-f1536-a)
    (& kat-f1536-b)
    (& kat-f1536-ab)
    (& kat-f1536-dense)
    (& kat-f1536-a-dense)
    (& kat-f1536-a-max)
    (& kat-f1536-a-inv)))

(test
  crypto-rsa-arith-factor-2048
  (factor-kat
    4096
    (& kat-f2048-p)
    (& kat-f2048-a)
    (& kat-f2048-b)
    (& kat-f2048-ab)
    (& kat-f2048-dense)
    (& kat-f2048-a-dense)
    (& kat-f2048-a-max)
    (& kat-f2048-a-inv)))

(cfg
  test
  (define (reduce-steps
    [ws : (&mut Workspace)]
    [ctx : (& ModulusContext)]
    [out : (&mut SecretLimbs)]
    [x : (& SecretLimbs)]) : i64
    (set! step-count 0)
    (test.assert-true (ok? (reduce! ws ctx out x)) "reduce status")
    step-count))

(cfg
  test
  (define (probe-count
    [ws : (&mut Workspace)]
    [candidate : (& CandidateModulus)]
    [base : (& SecretLimbs)]
    [expected : bool]) : i64
    (set! mont-mul-count 0)
    (match (probable-prime-round ws candidate base)
      [(OkProbe verdict)
        (test.assert-bool-eq verdict expected "Miller-Rabin verdict")]
      [(ErrProbe _) (test.assert-true false "Miller-Rabin status")])
    mont-mul-count))

(cfg
  test
  (define (candidate-code [ws : (&mut Workspace)] [p : (& SecretLimbs)]) : i64
    (match (candidate-new ws p)
      [(OkCandidate candidate)
        (close-candidate candidate)
        0]
      [(ErrCandidate error) (error-code error)])))

(test
  crypto-rsa-arith-reduce-probe-mask
  (let
    [class : RsaArithClass (class-of 2048)]
    (with
      ([ws (workspace-of class) close-workspace]
        [p (limbs-of class (FactorWidth) (& kat-f1024-p)) close-limbs]
        [a (limbs-of class (FactorWidth) (& kat-f1024-a)) close-limbs]
        [b (limbs-of class (FactorWidth) (& kat-f1024-b)) close-limbs]
        [sparse (limbs-of class (FactorWidth) (& kat-f1024-sparse)) close-limbs]
        [a-sparse
          (limbs-of class (FactorWidth) (& kat-f1024-a-sparse))
          close-limbs]
        [wide (limbs-of class (WideWidth) (& kat-f1024-wide)) close-limbs]
        [wide-p (limbs-of class (FactorWidth) (& kat-f1024-wide-p)) close-limbs]
        [ones (ones-of class (WideWidth)) close-limbs]
        [ones-p (limbs-of class (FactorWidth) (& kat-f1024-ones-p)) close-limbs]
        [near (limbs-of class (WideWidth) (& kat-f1024-near)) close-limbs]
        [near-p (limbs-of class (FactorWidth) (& kat-f1024-near-p)) close-limbs]
        [zero-wide (zero-of class (WideWidth)) close-limbs]
        [zero (zero-of class (FactorWidth)) close-limbs]
        [two (small-of class (FactorWidth) 2) close-limbs]
        [e (small-of class (FactorWidth) 65537) close-limbs]
        [composite
          (limbs-of class (FactorWidth) (& kat-crt-composite))
          close-limbs]
        [carmichael
          (limbs-of class (FactorWidth) (& kat-crt-carmichael))
          close-limbs]
        [out (zero-of class (FactorWidth)) close-limbs]
        [other (zero-of class (FactorWidth)) close-limbs]
        [wide-out (zero-of class (ModulusWidth)) close-limbs])
      (test.assert-false (same? (& a) (& b)) "distinct fixtures differ")
      (with
        ([candidate (candidate-of (&mut ws) (& p)) close-candidate])
        (let
          [ctx (candidate-context (& candidate))]
          (test.assert-true
            (ok? (mod-exp! (&mut ws) ctx (&mut out) (& a) (& sparse)))
            "sparse status")
          (test.assert-true (same? (& out) (& a-sparse)) "a^sparse")
          (test.assert-true
            (ok?
              (mod-exp-u32! (&mut ws) ctx (&mut out) (& a) (cast 65537 : u64)))
            "public exponent status")
          (test.assert-true
            (ok? (mod-exp! (&mut ws) ctx (&mut other) (& a) (& e)))
            "padded public exponent status")
          (test.assert-true
            (same? (& out) (& other))
            "u32 and padded exponent agree")
          (test.assert-i64-eq
            (status-code
              (mod-exp-u32!
                (&mut ws)
                ctx
                (&mut out)
                (& a)
                (cast 4294967296 : u64)))
            4
            "exponent above 32 bits")
          (let
            [steps : i64 (reduce-steps (&mut ws) ctx (&mut out) (& wide))]
            (test.assert-true (same? (& out) (& wide-p)) "wide mod p")
            (test.assert-i64-eq
              steps
              (* 32 (width-limbs class (WideWidth)))
              "one step per bit")
            (test.assert-i64-eq
              (reduce-steps (&mut ws) ctx (&mut out) (& ones))
              steps
              "all-ones work")
            (test.assert-true (same? (& out) (& ones-p)) "all ones mod p")
            (test.assert-i64-eq
              (reduce-steps (&mut ws) ctx (&mut out) (& near))
              steps
              "near-multiple work")
            (test.assert-true (same? (& out) (& near-p)) "near multiple mod p")
            (test.assert-i64-eq
              (reduce-steps (&mut ws) ctx (&mut out) (& zero-wide))
              steps
              "zero work")
            (test.assert-true (same? (& out) (& zero)) "zero mod p")
            (test.assert-true
              (workspace-wiped? (& ws))
              "workspace wiped after reduce"))
          (test.assert-i64-eq
            (status-code (mod-mul! (&mut ws) ctx (&mut wide-out) (& a) (& b)))
            3
            "output width mismatch")
          (test.assert-i64-eq
            (status-code (mod-mul! (&mut ws) ctx (&mut out) (& p) (& b)))
            7
            "operand not below modulus")
          (test.assert-i64-eq
            (status-code (require-distinct (& a) (& a)))
            5
            "alias")
          (with
            ([large (workspace-of (class-of 3072)) close-workspace])
            (test.assert-i64-eq
              (status-code (mod-mul! (&mut large) ctx (&mut out) (& a) (& b)))
              3
              "class mismatch"))
          (let
            [prime-work : i64 (probe-count (&mut ws) (& candidate) (& a) true)]
            (with
              ([fake (candidate-of (&mut ws) (& composite)) close-candidate]
                [tiny (candidate-of (&mut ws) (& carmichael)) close-candidate])
              (test.assert-i64-eq
                (probe-count (&mut ws) (& fake) (& two) false)
                prime-work
                "composite round work")
              (test.assert-i64-eq
                (probe-count (&mut ws) (& tiny) (& two) false)
                prime-work
                "Carmichael round work")))))
      (test.assert-i64-eq
        (candidate-code (&mut ws) (& zero))
        6
        "zero candidate")
      (with
        ([even (small-of class (FactorWidth) 10) close-limbs]
          [unit-value (small-of class (FactorWidth) 1) close-limbs]
          [three (small-of class (FactorWidth) 3) close-limbs])
        (test.assert-i64-eq
          (candidate-code (&mut ws) (& even))
          6
          "even candidate")
        (test.assert-i64-eq
          (candidate-code (&mut ws) (& unit-value))
          6
          "one candidate")
        (test.assert-i64-eq
          (candidate-code (&mut ws) (& two))
          6
          "two candidate")
        (test.assert-i64-eq
          (candidate-code (&mut ws) (& three))
          0
          "three admitted"))
      (match (limbs-less-mask (& a) (& p))
        [(OkMask mask) (test.assert-true (set? mask) "a < p")]
        [(ErrMask _) (test.assert-true false "less status")])
      (match (limbs-less-mask (& p) (& a))
        [(OkMask mask) (test.assert-false (set? mask) "p < a")]
        [(ErrMask _) (test.assert-true false "less status")])
      (match (limbs-less-mask (& a) (& a))
        [(OkMask mask) (test.assert-false (set? mask) "a < a")]
        [(ErrMask _) (test.assert-true false "less status")])
      (match (limbs-equal-mask (& zero) (& zero-wide))
        [(OkMask mask) (test.assert-true (set? mask) "zero-extended equality")]
        [(ErrMask _) (test.assert-true false "equal status")])
      (test.assert-true
        (ok? (limbs-select! (bit-not (cast 0 : u64)) (&mut out) (& a) (& b)))
        "select status")
      (test.assert-true (same? (& out) (& a)) "select all ones")
      (test.assert-true
        (ok? (limbs-select! (cast 0 : u64) (&mut out) (& a) (& b)))
        "select status")
      (test.assert-true (same? (& out) (& b)) "select zero"))))

(test
  crypto-rsa-arith-close-wipes
  (let
    [class : RsaArithClass (class-of 2048)]
    [value : SecretLimbs (limbs-of class (FactorWidth) (& kat-f1024-p))]
    [old : secret.SecretHandle value.value.handle]
    [ws : Workspace (workspace-of class)]
    [scratch : secret.SecretHandle ws.value.handle]
    (with
      ([candidate (candidate-of (&mut ws) (& value)) close-candidate])
      (test.assert-true (workspace-wiped? (& ws)) "setup wiped workspace"))
    (close-limbs value)
    (close-workspace ws)
    (test.assert-false
      (unsafe
        (secret.storage-live? old.storage old.generation))
      "value closed")
    (test.assert-false
      (unsafe
        (secret.storage-live? scratch.storage scratch.generation))
      "workspace closed")
    (let
      [bits : u8 (cast 0 : u8)]
      (for [i (iterator.range 0 128)]
        (set!
          bits
          (bit-or
            bits
            (unsafe
              (ptr-read (ptr-offset (secret.storage-data old.storage) i))))))
      (test.assert-true (= bits (cast 0 : u8)) "closed value wiped"))))

(cfg
  test
  (define (release-count
    [ws : (&mut Workspace)]
    [key : (& KeyModulus)]
    [s : (& SecretLimbs)]
    [m : (& SecretLimbs)]
    [expected : (& buf.ByteBuf)]) : i64
    (set! mont-mul-count 0)
    (match (release-verified ws key s m)
      [(OkRelease encoded)
        (test.assert-i64-eq
          (buf.length (& encoded))
          (buf.length expected)
          "release width")
        (for [i (iterator.range 0 (buf.length expected))]
          (test.assert-true
            (= (buf.ref (& encoded) i) (buf.ref expected i))
            "released signature"))]
      [(ErrRelease error)
        (test.assert-i64-eq (error-code error) 8 "fault detected")
        (test.assert-i64-eq (buf.length expected) 0 "unexpected fault")])
    mont-mul-count))

(test
  crypto-rsa-arith-crt-fault-check
  (let
    [class : RsaArithClass (class-of 2048)]
    [n-bytes : buf.ByteBuf (hex-bytes (& kat-crt-n))]
    [e-bytes : buf.ByteBuf (hex-bytes (& "010001"))]
    [s-bytes : buf.ByteBuf (hex-bytes (& kat-crt-s))]
    [none : buf.ByteBuf (buf.with-capacity 0)]
    [key : core.RsaPublicKey
      (match (core.parse-public-key
        (buf.as-bytes (& n-bytes))
        (buf.as-bytes (& e-bytes)))
        [(OkRsaPublicKey key) key]
        [(ErrRsaPublicKey _) (io.panic "public key")])]
    (with
      ([ws (workspace-of class) close-workspace]
        [p (limbs-of class (FactorWidth) (& kat-crt-p)) close-limbs]
        [q (limbs-of class (FactorWidth) (& kat-crt-q)) close-limbs]
        [n (limbs-of class (ModulusWidth) (& kat-crt-n)) close-limbs]
        [dp (limbs-of class (FactorWidth) (& kat-crt-dp)) close-limbs]
        [dq (limbs-of class (FactorWidth) (& kat-crt-dq)) close-limbs]
        [q-inverse (limbs-of class (FactorWidth) (& kat-crt-qinv)) close-limbs]
        [m (limbs-of class (ModulusWidth) (& kat-crt-m)) close-limbs]
        [expected (limbs-of class (ModulusWidth) (& kat-crt-s)) close-limbs]
        [one (small-of class (FactorWidth) 1) close-limbs]
        [e (small-of class (FactorWidth) 65537) close-limbs]
        [mp (zero-of class (FactorWidth)) close-limbs]
        [mq (zero-of class (FactorWidth)) close-limbs]
        [s1 (zero-of class (FactorWidth)) close-limbs]
        [s2 (zero-of class (FactorWidth)) close-limbs]
        [h (zero-of class (FactorWidth)) close-limbs]
        [p-minus-one (zero-of class (FactorWidth)) close-limbs]
        [residue (zero-of class (FactorWidth)) close-limbs]
        [product (zero-of class (ModulusWidth)) close-limbs]
        [s (zero-of class (ModulusWidth)) close-limbs]
        [bad (zero-of class (ModulusWidth)) close-limbs]
        [modulus (key-modulus-of (&mut ws) (& key)) close-key-modulus])
      (test.assert-true (workspace-wiped? (& ws)) "workspace wiped after setup")
      (test.assert-true
        (ok? (limbs-mul! (&mut product) (& p) (& q)))
        "p*q status")
      (test.assert-true (same? (& product) (& n)) "p*q = n")
      (test.assert-true
        (ok? (limbs-sub-small! (&mut p-minus-one) (& p) 1))
        "p-1 status")
      (test.assert-true
        (ok? (limbs-mul! (&mut product) (& e) (& dp)))
        "e*dP status")
      (test.assert-true
        (ok?
          (limbs-reduce! (&mut ws) (&mut residue) (& product) (& p-minus-one)))
        "even modulus reduce status")
      (test.assert-true (same? (& residue) (& one)) "e*dP = 1 mod p-1")
      (test.assert-true
        (ok? (limbs-mul! (&mut product) (& q-inverse) (& q)))
        "qInv*q status")
      (test.assert-true
        (ok? (limbs-reduce! (&mut ws) (&mut residue) (& product) (& p)))
        "odd modulus reduce status")
      (test.assert-true (same? (& residue) (& one)) "qInv*q = 1 mod p")
      (test.assert-i64-eq
        (status-code (limbs-sub-small! (&mut residue) (& one) 2))
        7
        "subtraction underflow")
      (with
        ([prime-p (prime-of (&mut ws) (& p)) close-prime]
          [prime-q (prime-of (&mut ws) (& q)) close-prime])
        (let
          [ctx-p (prime-context (& prime-p))]
          [ctx-q (prime-context (& prime-q))]
          (test.assert-true
            (ok? (reduce! (&mut ws) ctx-p (&mut mp) (& m)))
            "m mod p")
          (test.assert-true
            (ok? (reduce! (&mut ws) ctx-q (&mut mq) (& m)))
            "m mod q")
          (test.assert-true
            (ok? (mod-exp! (&mut ws) ctx-p (&mut s1) (& mp) (& dp)))
            "s1")
          (test.assert-true
            (ok? (mod-exp! (&mut ws) ctx-q (&mut s2) (& mq) (& dq)))
            "s2")
          (test.assert-true
            (ok?
              (crt-h!
                (&mut ws)
                (& prime-p)
                (&mut h)
                (& s1)
                (& s2)
                (& q-inverse)))
            "h status")
          (test.assert-true
            (ok?
              (crt-recombine! (&mut ws) (& modulus) (&mut s) (& q) (& h) (& s2)))
            "recombine status")
          (test.assert-true (same? (& s) (& expected)) "CRT signature")
          (test.assert-true
            (workspace-wiped? (& ws))
            "workspace wiped after recombine")
          (let
            [pass-work : i64
              (release-count (&mut ws) (& modulus) (& s) (& m) (& s-bytes))]
            (test.assert-true
              (workspace-wiped? (& ws))
              "workspace wiped after release")
            (test.assert-true
              (ok? (limbs-sub-small! (&mut bad) (& s) 1))
              "flip s")
            (test.assert-i64-eq
              (release-count (&mut ws) (& modulus) (& bad) (& m) (& none))
              pass-work
              "fault work")
            (test.assert-true
              (workspace-wiped? (& ws))
              "workspace wiped after fault")
            (test.assert-i64-eq
              (release-count (&mut ws) (& modulus) (& n) (& m) (& none))
              pass-work
              "out-of-range work"))
          (test.assert-true (ok? (limbs-sub-small! (&mut h) (& p) 1)) "h = p-1")
          (test.assert-i64-eq
            (status-code
              (crt-recombine! (&mut ws) (& modulus) (&mut s) (& q) (& h) (& q)))
            7
            "q*(p-1)+q = n is rejected")
          (with
            ([zero (zero-of class (ModulusWidth)) close-limbs])
            (test.assert-true
              (same? (& s) (& zero))
              "rejected recombination zeroed"))
          (test.assert-true
            (workspace-wiped? (& ws))
            "workspace wiped after rejection"))))))

(test
  crypto-rsa-arith-add-abs-diff-retire
  (let
    [class : RsaArithClass (class-of 2048)]
    (with
      ([ws (workspace-of class) close-workspace]
        [five (small-of class (FactorWidth) 5) close-limbs]
        [nine (small-of class (FactorWidth) 9) close-limbs]
        [four (small-of class (FactorWidth) 4) close-limbs]
        [fourteen (small-of class (FactorWidth) 14) close-limbs]
        [ones (ones-of class (FactorWidth)) close-limbs]
        [ones-less-five (zero-of class (FactorWidth)) close-limbs]
        [hundred (small-of class (ModulusWidth) 100) close-limbs]
        [ninety-five (small-of class (ModulusWidth) 95) close-limbs]
        [out (zero-of class (FactorWidth)) close-limbs]
        [wide (zero-of class (ModulusWidth)) close-limbs]
        [p (limbs-of class (FactorWidth) (& kat-crt-p)) close-limbs]
        [q (limbs-of class (FactorWidth) (& kat-crt-q)) close-limbs])
      (test.assert-true (ok? (limbs-add-small! (&mut out) (& five) 9)) "5+9")
      (test.assert-true (same? (& out) (& fourteen)) "5+9 = 14")
      (test.assert-i64-eq
        (status-code (limbs-add-small! (&mut out) (& ones) 1))
        7
        "addition overflow")
      (test.assert-true (same? (& out) (& fourteen)) "overflow wrote nothing")
      (test.assert-true
        (ok? (limbs-abs-diff! (&mut out) (& five) (& nine)))
        "|5-9|")
      (test.assert-true (same? (& out) (& four)) "|5-9| = 4")
      (test.assert-true
        (ok? (limbs-abs-diff! (&mut out) (& nine) (& five)))
        "|9-5|")
      (test.assert-true (same? (& out) (& four)) "|9-5| = 4")
      (test.assert-true
        (ok? (limbs-sub-small! (&mut ones-less-five) (& ones) 5))
        "ones-5")
      (test.assert-true
        (ok? (limbs-abs-diff! (&mut out) (& five) (& ones)))
        "|5-max|")
      (test.assert-true (same? (& out) (& ones-less-five)) "|5-max| = max-5")
      (test.assert-true
        (ok? (limbs-abs-diff! (&mut wide) (& five) (& hundred)))
        "mixed widths")
      (test.assert-true (same? (& wide) (& ninety-five)) "|5-100| = 95")
      (test.assert-i64-eq
        (status-code (limbs-abs-diff! (&mut wide) (& five) (& nine)))
        3
        "output width")
      (let
        [prime : PrimeFactor (prime-of (&mut ws) (& p))]
        [context : secret.SecretHandle prime.context.value.handle]
        [value : secret.SecretHandle q.value.handle]
        (prime-retire! (&mut prime))
        (limbs-retire! (&mut q))
        (test.assert-false
          (unsafe
            (secret.storage-live? context.storage context.generation))
          "prime retired")
        (test.assert-false
          (unsafe
            (secret.storage-live? value.storage value.generation))
          "value retired")
        (test.assert-false (same? (& q) (& q)) "retired value unreadable")
        (test.assert-i64-eq
          (status-code (fermat-invert! (&mut ws) (& prime) (&mut out) (& five)))
          1
          "retired prime unusable")
        (close-prime prime)))))

;: n = 2^2048 + 1 is shorter than its 3072-bit class; 1 and n-1 are fixed
;: points of x^e for odd e, so both must pass the fault check.
(test
  crypto-rsa-arith-short-modulus-release
  (let
    [class : RsaArithClass (class-of 3072)]
    [n-bytes : buf.ByteBuf
      (hex-bytes
        "0100000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000001")]
    [e-bytes : buf.ByteBuf (hex-bytes "010001")]
    [one-bytes : buf.ByteBuf
      (hex-bytes
        "0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000001")]
    [top-bytes : buf.ByteBuf
      (hex-bytes
        "0100000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000")]
    [key : core.RsaPublicKey
      (match (core.parse-public-key
        (buf.as-bytes (& n-bytes))
        (buf.as-bytes (& e-bytes)))
        [(OkRsaPublicKey key) key]
        [(ErrRsaPublicKey _) (io.panic "public key")])]
    (with
      ([ws (workspace-of class) close-workspace]
        [one (raw-limbs class (ModulusWidth) (& one-bytes)) close-limbs]
        [top (raw-limbs class (ModulusWidth) (& top-bytes)) close-limbs]
        [modulus (key-modulus-of (&mut ws) (& key)) close-key-modulus])
      (let
        [work : i64
          (release-count (&mut ws) (& modulus) (& one) (& one) (& one-bytes))]
        (test.assert-i64-eq
          (release-count (&mut ws) (& modulus) (& top) (& top) (& top-bytes))
          work
          "n-1 release work")
        (test.assert-true (workspace-wiped? (& ws)) "workspace wiped")))))