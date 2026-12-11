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
;# values class/32 limbs and wide values class/32 + 8 limbs, each limb
;# zero-extended in its own 64-bit word. Exact factor and exponent bit
;# lengths never change an allocation, loop count, branch, memory index or
;# error category. Callers allocate a `Workspace` and every
;# owner before secret work; the kernels themselves allocate nothing, wipe the
;# whole workspace on every exit after it was written, and reject width,
;# class and alias errors before reading a secret.
;#
;# Montgomery products use CIOS over two words of the multiplier per pass
;# with one masked final subtraction; a square is a product of a value with
;# itself. Exponentiation runs fixed 4-bit windows over every bit of the
;# padded exponent: four squarings, a masked scan of the whole 16-entry table
;# and one product per window. Reductions of any width shift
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

;: `slot-count` scratch slots of 2F+2 limbs for one class.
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
  (OkPtr (MutPtr u64))
  (ErrPtr RsaArithError))

;: Raw pointers of one operation. `m`, `rr` and `one` belong to the modulus.
(defstruct Frame
  (w (MutPtr u64))
  (m (MutPtr u64))
  (rr (MutPtr u64))
  (one (MutPtr u64))
  (n0 u64)
  (n i64)
  (slot i64))

;: A Frame, or a public failure raised before secret work.
(defenum FrameResult
  (:must-use)
  (OkFrame Frame)
  (ErrFrame RsaArithError))

;: Bytes of storage per limb: a 32-bit limb lives zero-extended in a word,
;: so loads need no widening.
(define limb-bytes : i64
  8)

;: Mask of the low 32 bits of a u64 limb product.
(define limb-mask : u64
  (cast 4294967295 : u64))

;: Workspace slot: Montgomery multiplication scratch.
(define slot-t : i64
  0)

;: Workspace slot: Temporary value.
(define slot-tmp : i64
  1)

;: Workspace slot: Accumulator of an exponentiation.
(define slot-acc : i64
  2)

;: Workspace slot: Montgomery-form base of an exponentiation.
(define slot-base : i64
  3)

;: Workspace slot: First auxiliary value.
(define slot-aux : i64
  4)

;: Workspace slot: Second auxiliary value.
(define slot-aux2 : i64
  5)

;: Workspace slot: Public modulus of a fault check.
(define slot-n : i64
  6)

;: Workspace slot: R^2 mod n of a fault check.
(define slot-rr : i64
  7)

;: Workspace slot: R mod n of a fault check.
(define slot-one : i64
  8)

;: Workspace slot: First of the window table's slots, one n-limb entry
;: per window value.
(define slot-table : i64
  9)

;: Exponent bits per fixed window.
(define window-bits : i64
  4)

;: Entries of a window table: base^0 through base^15.
(define window-entries : i64
  16)

;: Number of workspace slots.
(define slot-count : i64
  25)
(cfg
  test
  (define mont-mul-count : i64
    0))
(cfg
  test
  (define step-count : i64
    0))

;: Read one limb; its word's high half is always zero.
(defmacro (ld [p : Expr] [i : Expr]) : u64
  `(ptr-read (ptr-offset ,p ,i)))

;: Store the low 32 bits of a value as one limb.
(defmacro (st! [p : Expr] [i : Expr] [v : Expr]) : unit
  `(ptr-write! (ptr-offset ,p ,i) (bit-and ,v limb-mask)))

;: Limb `i` of an `n`-limb value, zero past its public width.
(defmacro (ldz [p : Expr] [i : Expr] [n : Expr]) : u64
  `(if (< ,i ,n)
    (ld ,p ,i)
    (cast 0 : u64)))

;: Copy `n` limbs.
(unsafe
  (define (copy! [dst : (MutPtr u64)] [src : (MutPtr u64)] [n : i64]) : unit
    (unsafe
      (for [i (iterator.range 0 n)]
        (st! dst i (ld src i))))))

;: Store a public small value in `n` limbs.
(unsafe
  (define (set-small! [dst : (MutPtr u64)] [n : i64] [value : u64]) : unit
    (unsafe
      (for [i (iterator.range 0 n)]
        (st!
          dst
          i
          (cond [(= i 0) value] [(= i 1) (shr value 32)] [else (cast 0 : u64)]))))))

;: out = a - b over `n` limbs; return the final borrow bit.
(unsafe
  (define (sub-limbs!
    [out : (MutPtr u64)]
    [a : (MutPtr u64)]
    [b : (MutPtr u64)]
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
    [out : (MutPtr u64)]
    [a : (MutPtr u64)]
    [b : (MutPtr u64)]
    [n : i64]) : unit
    (unsafe
      (for [i (iterator.range 0 n)]
        (st! out i (secret.select-u64 mask (ld a i) (ld b i)))))))

;: All ones when the zero-extended values differ.
(unsafe
  (define (difference-mask
    [a : (MutPtr u64)]
    [an : i64]
    [b : (MutPtr u64)]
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
    [a : (MutPtr u64)]
    [an : i64]
    [b : (MutPtr u64)]
    [bn : i64]) : u64
    (unsafe
      (let
        [borrow : u64 0]
        (for [i (iterator.range 0 (max an bn))]
          (set! borrow (shr (- (- (ldz a i an) (ldz b i bn)) borrow) 63)))
        (secret.mask-u64 borrow)))))

;: All ones when every limb is zero.
(unsafe
  (define (zero-mask [a : (MutPtr u64)] [n : i64]) : u64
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

;: CIOS Montgomery product out = a*b/R mod m, radix 2^32, R = 2^(32n), for
;: an even public n. Each pass takes two words of b: one sweep over t adds
;: a*b[2r] and q0*m, and one word behind it a*b[2r+1] and q1*m, each with
;: its own product and reduction carries, so t is read and written once per
;: two words. Inputs below m keep t below 2m in n+1 limbs; one masked
;: subtraction finishes. `t` holds n+1 limbs. `out` may alias `a` or `b`;
;: a square passes the same value twice.
(unsafe
  (define (mont-mul!
    [out : (MutPtr u64)]
    [a : (MutPtr u64)]
    [b : (MutPtr u64)]
    [m : (MutPtr u64)]
    [n0 : u64]
    [t : (MutPtr u64)]
    [n : i64]) : unit
    (unsafe
      (cfg test (set! mont-mul-count (+ mont-mul-count 1)))
      (for [i (iterator.range 0 (+ n 1))]
        (st! t i 0))
      (for [r (iterator.range 0 (/ n 2))]
        (let
          [b0 : u64 (ld b (* 2 r))]
          [b1 : u64 (ld b (+ (* 2 r) 1))]
          [first : u64 (+ (ld t 0) (* (ld a 0) b0))]
          [q0 : u64 (bit-and (* first n0) limb-mask)]
          [carry0 : u64 (shr first 32)]
          [reduce0 : u64 (shr (+ (bit-and first limb-mask) (* q0 (ld m 0))) 32)]
          [second : u64 (+ (+ (ld t 1) (* (ld a 1) b0)) carry0)]
          [shifted : u64
            (+ (+ (bit-and second limb-mask) (* q0 (ld m 1))) reduce0)]
          [lead : u64 (+ (bit-and shifted limb-mask) (* (ld a 0) b1))]
          [q1 : u64 (bit-and (* lead n0) limb-mask)]
          [carry1 : u64 (shr lead 32)]
          [reduce1 : u64 (shr (+ (bit-and lead limb-mask) (* q1 (ld m 0))) 32)]
          (set! carry0 (shr second 32))
          (set! reduce0 (shr shifted 32))
          (for [j (iterator.range 2 n)]
            (let
              [sum0 : u64 (+ (+ (ld t j) (* (ld a j) b0)) carry0)]
              [row0 : u64
                (+ (+ (bit-and sum0 limb-mask) (* q0 (ld m j))) reduce0)]
              [sum1 : u64
                (+ (+ (bit-and row0 limb-mask) (* (ld a (- j 1)) b1)) carry1)]
              [row1 : u64
                (+ (+ (bit-and sum1 limb-mask) (* q1 (ld m (- j 1)))) reduce1)]
              (st! t (- j 2) row1)
              (set! carry0 (shr sum0 32))
              (set! reduce0 (shr row0 32))
              (set! carry1 (shr sum1 32))
              (set! reduce1 (shr row1 32))))
          (let
            [top0 : u64 (+ (+ (ld t n) carry0) reduce0)]
            [sum1 : u64
              (+ (+ (bit-and top0 limb-mask) (* (ld a (- n 1)) b1)) carry1)]
            [row1 : u64
              (+ (+ (bit-and sum1 limb-mask) (* q1 (ld m (- n 1)))) reduce1)]
            [top1 : u64 (+ (+ (shr top0 32) (shr sum1 32)) (shr row1 32))]
            (st! t (- n 2) row1)
            (st! t (- n 1) top1)
            (st! t n (shr top1 32)))))
      (finish-reduction! out t (ld t n) m n))))

;: out = r - m when that does not borrow past the high word `top`, else r:
;: the one masked subtraction that brings a Montgomery result below 2m
;: under m.
(unsafe
  (define (finish-reduction!
    [out : (MutPtr u64)]
    [r : (MutPtr u64)]
    [top : u64]
    [m : (MutPtr u64)]
    [n : i64]) : unit
    (unsafe
      (let
        [borrow : u64 (sub-limbs! out r m n)]
        [keep : u64 (secret.mask-u64 (shr (- top borrow) 63))]
        (select-limbs! keep out r out n)))))

;: acc = 2*acc + bit mod m for acc below m, with one masked subtraction.
(unsafe
  (define (double-add!
    [acc : (MutPtr u64)]
    [bit : u64]
    [m : (MutPtr u64)]
    [tmp : (MutPtr u64)]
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
    [acc : (MutPtr u64)]
    [x : (MutPtr u64)]
    [xn : i64]
    [m : (MutPtr u64)]
    [tmp : (MutPtr u64)]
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
    [out : (MutPtr u64)]
    [a : (MutPtr u64)]
    [b : (MutPtr u64)]
    [m : (MutPtr u64)]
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

;: Window table entry `k`: base^k in the Montgomery domain.
(unsafe
  (define (table-entry [f : Frame] [k : i64]) : (MutPtr u64)
    (unsafe
      (ptr-offset (slot f slot-table) (* k f.n)))))

;: Fill the window table with base^0 through base^15 for a base below m.
(unsafe
  (define (fill-table! [base : (MutPtr u64)] [f : Frame]) : unit
    (unsafe
      (copy! (table-entry f 0) f.one f.n)
      (copy! (table-entry f 1) base f.n)
      (for [k (iterator.range 2 window-entries)]
        (mont-mul!
          (table-entry f k)
          (table-entry f (- k 1))
          base
          f.m
          f.n0
          (slot f slot-t)
          f.n)))))

;: out = table entry `digit` for a secret digit below 16. Every entry is
;: read in full and masked in, so the digit picks no branch or address.
(unsafe
  (define (table-select! [out : (MutPtr u64)] [digit : u64] [f : Frame]) : unit
    (unsafe
      (set-small! out f.n 0)
      (for [k (iterator.range 0 window-entries)]
        (let
          [hit : u64
            (bit-not (secret.nonzero-mask-u64 (bit-xor digit (cast k : u64))))]
          [entry : (MutPtr u64) (table-entry f k)]
          (for [i (iterator.range 0 f.n)]
            (st! out i (bit-or (ld out i) (bit-and hit (ld entry i))))))))))

;: Window `k` of a padded exponent: its bits 4k through 4k+3.
(unsafe
  (define (window-digit [e : (MutPtr u64)] [k : i64]) : u64
    (unsafe
      (bit-and
        (shr (ld e (/ (* window-bits k) 32)) (% (* window-bits k) 32))
        (cast 15 : u64)))))

;: acc = base^e in the Montgomery domain by fixed 4-bit windows, top first.
;: Every one of the 8*en windows squares four times, selects its table
;: entry by a full masked scan and multiplies once, so no exponent bit
;: picks a branch or an index. base^0 is the Montgomery one.
(unsafe
  (define (mont-exp!
    [acc : (MutPtr u64)]
    [base : (MutPtr u64)]
    [e : (MutPtr u64)]
    [en : i64]
    [f : Frame]) : unit
    (unsafe
      (let
        [t : (MutPtr u64) (slot f slot-t)]
        [tmp : (MutPtr u64) (slot f slot-tmp)]
        [windows : i64 (/ (* 32 en) window-bits)]
        (fill-table! base f)
        (copy! acc f.one f.n)
        (for [i (iterator.range 0 windows)]
          (for [_ (iterator.range 0 window-bits)]
            (mont-mul! acc acc acc f.m f.n0 t f.n))
          (table-select! tmp (window-digit e (- (- windows 1) i)) f)
          (mont-mul! acc acc tmp f.m f.n0 t f.n))))))

;: -m^-1 mod 2^32 for odd `low` by five Newton steps (3 -> 96 bits).
(define (n0-inverse [low : u64]) : u64
  (let
    [x : u64 low]
    (for [_ (iterator.range 0 5)]
      (set! x (* x (- (cast 2 : u64) (* low x)))))
    (bit-and (- (cast 0 : u64) x) limb-mask)))

;: Slot `k` of a frame's workspace.
(unsafe
  (define (slot [f : Frame] [k : i64]) : (MutPtr u64)
    (unsafe
      (ptr-offset f.w (* k f.slot)))))

;: out = a/R mod m: the Montgomery product with ordinary one.
(unsafe
  (define (from-mont! [out : (MutPtr u64)] [a : (MutPtr u64)] [f : Frame]) : unit
    (unsafe
      (let
        [unit-slot : (MutPtr u64) (slot f slot-aux2)]
        (set-small! unit-slot f.n 1)
        (mont-mul! out a unit-slot f.m f.n0 (slot f slot-t) f.n)))))

;: Volatile-wipe every workspace slot and reclaim retired kernel frames.
(unsafe
  (define (finish! [f : Frame]) : unit
    (unsafe
      (secret.wipe-words! f.w (* slot-count f.slot)))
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
      (secret.bytes-read-pointer owner 0 (* limb-bytes count)))
      [(SecretReadOk data)
        (OkPtr
          (unsafe
            (ptr-cast data : (MutPtr u64))))]
      [(SecretReadErr error) (ErrPtr (ArithStorage error))])))

;: Checked write pointer to `count` limbs.
(unsafe
  (define (write-limbs [owner : (&mut secret.SecretBytes)] [count : i64]) : PtrResult
    (match (unsafe
      (secret.bytes-write-pointer owner 0 (* limb-bytes count)))
      [(SecretWriteOk data)
        (OkPtr
          (unsafe
            (ptr-cast data : (MutPtr u64))))]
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
    (OkLimbs (SecretLimbs (try (zeroed-storage (* limb-bytes count))) count))))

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
      [owned (try (zeroed-storage (* limb-bytes count)))]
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
    [small : (Array u64 2) (array (bit-and k limb-mask) (shr k 32))]
    [y : (MutPtr u64)
      (unsafe
        (ptr-cast (ptr-addr-of small) : (MutPtr u64)))]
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
    [small : (Array u64 2) (array (bit-and k limb-mask) (shr k 32))]
    [y : (MutPtr u64)
      (unsafe
        (ptr-cast (ptr-addr-of small) : (MutPtr u64)))]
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
      (Workspace
        (try (zeroed-storage (* limb-bytes (* slot-count slot))))
        factor))))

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
    [source : (MutPtr u64)]) : ArithStatus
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
          (st! c i (cast (array-ref key.modulus.limbs i) : u64)))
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
        (ModulusContext (try (zeroed-storage (* limb-bytes (+ (* 3 n) 1)))) n)]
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
      [three : (Array u64 1) (array (cast 3 : u64))]
      [admitted : u64
        (unsafe
          (bit-and
            (secret.mask-u64 (ld source 0))
            (bit-not
              (less-mask
                source
                n
                (ptr-cast (ptr-addr-of three) : (MutPtr u64))
                1))))]
      (unless (set? admitted) (return (ErrCandidate (ArithInvalidCandidate))))
      (let
        [context : ModulusContext
          (ModulusContext (try (zeroed-storage (* limb-bytes (+ (* 3 n) 1)))) n)]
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
    [o : (MutPtr u64)]
    [x : (MutPtr u64)]
    [e : (MutPtr u64)]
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
;: the caller draws bases from [2, m-2]. With m-1 = 2^s*d and y_i =
;: x^((m-1)/2^i), m passes when y_s = 1 or y_i = -1 for some i in [1, s].
;: s comes from a masked scan of all 32n-1 bits. x^(m-1) runs over fixed
;: 4-bit windows of m-1 from the top, and each of its 32n squarings yields
;: an exact y_i in every window wholly below s, whose digits are zero; those
;: are checked masked. The window that holds s is saved masked at its start
;: and replayed bit by bit, four squarings and four masked products, for
;: exact y_i up to s. Every position is computed and checked; masks alone
;: pick which checks count.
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
          [t : (MutPtr u64) (slot f slot-t)]
          [tmp : (MutPtr u64) (slot f slot-tmp)]
          [acc : (MutPtr u64) (slot f slot-acc)]
          [xm : (MutPtr u64) (slot f slot-base)]
          [saved : (MutPtr u64) (slot f slot-aux)]
          [minus-one : (MutPtr u64) (slot f slot-n)]
          [windows : i64 (/ (* 32 n) window-bits)]
          [twos : u64 1]
          [active : u64 (bit-not (cast 0 : u64))]
          [digit : u64 0]
          [probable : u64 0]
          (for [i (iterator.range 1 (* 32 n))]
            (set!
              active
              (bit-and
                active
                (secret.mask-u64
                  (bit-xor (bit-and (shr (ld f.m (/ i 32)) (% i 32)) 1) 1))))
            (set! twos (+ twos (bit-and active 1))))
          (let
            [home : u64 (shr twos 2)]
            [_ : u64 (sub-limbs! minus-one f.m f.one n)]
            (mont-mul! xm x f.rr f.m f.n0 t n)
            (fill-table! xm f)
            (copy! acc f.one n)
            (for [i (iterator.range 0 windows)]
              (let
                [k : i64 (- (- windows 1) i)]
                [here : u64
                  (bit-not
                    (secret.nonzero-mask-u64 (bit-xor (cast k : u64) home)))]
                [below : u64 (secret.mask-u64 (shr (- (cast k : u64) home) 63))]
                [value : u64
                  (bit-and
                    (window-digit f.m k)
                    (if (= k 0)
                      (cast 14 : u64)
                      (cast 15 : u64)))]
                (select-limbs! here saved acc saved n)
                (set! digit (secret.select-u64 here value digit))
                (for [_ (iterator.range 1 window-bits)]
                  (mont-mul! acc acc acc f.m f.n0 t n)
                  (set!
                    probable
                    (bit-or
                      probable
                      (bit-and
                        below
                        (bit-not (difference-mask acc n minus-one n))))))
                (mont-mul! acc acc acc f.m f.n0 t n)
                (table-select! tmp value f)
                (mont-mul! acc acc tmp f.m f.n0 t n)
                (set!
                  probable
                  (bit-or
                    probable
                    (bit-and
                      (if (= k 0)
                        (cast 0 : u64)
                        below)
                      (bit-not (difference-mask acc n minus-one n)))))))
            (copy! acc saved n)
            (for [j (iterator.range 1 (+ window-bits 1))]
              (let
                [position : u64
                  (- (* (cast window-bits : u64) (+ home 1)) (cast j : u64))]
                [counted : u64
                  (bit-and
                    (bit-not (secret.mask-u64 (shr (- twos position) 63)))
                    (secret.nonzero-mask-u64 position))]
                [at-s : u64
                  (bit-not (secret.nonzero-mask-u64 (bit-xor position twos)))]
                (mont-mul! acc acc acc f.m f.n0 t n)
                (mont-mul! tmp acc xm f.m f.n0 t n)
                (select-limbs!
                  (secret.mask-u64 (shr digit (cast (- window-bits j) : u64)))
                  acc
                  tmp
                  acc
                  n)
                (set!
                  probable
                  (bit-or
                    (bit-or
                      probable
                      (bit-and
                        counted
                        (bit-not (difference-mask acc n minus-one n))))
                    (bit-and at-s (bit-not (difference-mask acc n f.one n)))))))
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
          [e : (MutPtr u64) (slot f slot-n)]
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
          [reduced : (MutPtr u64) (slot f slot-aux)]
          [difference : (MutPtr u64) (slot f slot-n)]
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
            [e : (MutPtr u64) (slot f slot-aux)]
            [result : (MutPtr u64) (slot f slot-base)]
            (set-small! e 1 modulus.exponent)
            (exp-into! result x e 1 f)
            (bit-and
              (bit-and (less-mask x n f.m n) (less-mask y n f.m n))
              (bit-not
                (secret.nonzero-mask-u64
                  (secret.difference-bits
                    (ptr-cast result : (Ptr u8))
                    (ptr-cast y : (Ptr u8))
                    (* limb-bytes n)))))))]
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
      [bytes : i64 (* limb-bytes (* slot-count (+ (* 2 ws.factor-limbs) 2)))]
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
                (+ (* 40 (width-limbs class (FactorWidth))) 16)
                "five Montgomery products per 4-bit window, the table and conversions")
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
(cfg
  test
  (define kat-f4096-p : String
    "d312c4db6a692b2d2d02badc1c8e3520c115747a59179fde30524c0607d9dd06717faca8afe694072df0bab652c30276cf67b89b1b975cc6cc1eda48ceab8dab4881425aff07be60eda343f7e85e268b7bcdc222a4a0e915ee51354d9e080de4ed7a436c9fa75384c20e21c1a590a0614a7f90564b98dc289993748df846e5fe99077264475307c916006da7dfdac5f2d5ab89dcf864958ab080075d62d8225a9ecdf736677a0808ceb3e981cac20558063cad5a1395a75f8c90d3ea6bb33c05875e3e9eb5c39f5a33e48e7bdd4eab9764be7d4c28343a98dcfe556b9f7f603028ab9bf17f71fdb8f8332c4be098b4faec5c275697676a7ead2acb989b9eb31aa14addb7dab882a05403e623396e1bdcfa370a3f69cea7bb5e4308bc3109d24b3cdce1920037ae242301a3ac854990e7589f48cc14c210bd2a6a78c1ad087f87ae788316175d375ed450a04f8a27a35fe1f30d4e080b21fcf836e036d27a1de7824ef3373a3d4ca015486aff9a814588a4a26fe6921142457d57dbd1b4f8710b43f4c7bb921451d74380a7f1565f5c38ae9f04a06ac5a7ec824e777d07e1a1965d04d0342c802aa1ccf6d9593be28acaa191a07e145bce5e45369c86f8f27f33d31c0bda99ae8e167f12f1b2217296ff3e8b65fb189cfe04a42fd148f19dc93c3d80bbb0f11a79830f4200524dfedfb134e04d47c89e329618342cbd1d4a8115"))
(cfg
  test
  (define kat-f4096-a : String
    "a3e61ba93f8994f0a047b8f7e94763f451891156b3611e868d3859dfd957b3a1a9a4e1c6a9ac43be2c8bc1350ccdda4f7cd2c139794f1f3bea8443bdb67f35d414d5848e368a0ee2e47720c0594ce88cb4679b349a48684ce4eec1458be18e3ae99a41fd9996f6e565082a573de97c83242e7bc88e69cb1f09963bbaeb45b8678a90928371180c02528566998da8f22afb6e97421e6f4dcb5166710d100f3c2d0481e3c5e343673e72136e6b5fcb35c8c60c8cc6662b36cfe46d55434f6e85dffc0b374dbf3316ac9bee57af6d5ba88ce26187820d180e8043128dd0590d736bd87a48ce12a8653a7f740ed131f6a5a37d10a45a25d032daab6ec1df9f8b4505b605fe6afdeb59772768324a8445213f3f6d60ffdd37438e4b623a84f989548b37f6dbf9b79916be130a17845b9a23ae2ddc17ffd3fc419f154e6a4b25aef0102d87817168b8e7fd06ddb40de971c3fbc8c1e0490a44759db4fc625bbdca4e32be7d92ff95219d58188487c9a382f7d9893dd85fd715e9246aeefefb01fe2568c40270e27c69660a039ea41e1e95a0bd0e9285ea1b357ffb726fb4a6fd58e1c7056c064ef5a0e3ef85642eb4bfabab545cd0b88ce580566e423cfddf4538bfdd0ef06ed5d4ada38c95208e5044ebcd102654ea60ee65162dfa9076875777552b63386e7002b1bc3bad503822b173db62285cd7668b911aa6f22d67ce258c9765"))
(cfg
  test
  (define kat-f4096-b : String
    "309e8682a9289339e9b42d8fe41ae14ee502d49716842498bbec54bb964601f18bd0978c2f28220902154e261b2f602ed79b57672380c4f36d494cb77d4a9bf313a2226480041eb67a62f70be19867418a0d34238512258f832cb4cbc8b189563ccfe09815ef6b57a7d577770b86ecf17a9825844deaa79736e22e391574647a1067611fbdc8a96c463115845eb8daea57e607fbc36df1e4f5e89a8657914c832fbf16aa6da980f7a20b0d042e9309a561dbc251704ec92d42287978a4efbc52624e20a8dbb58aaed0b6790efa39494dfa5761faca598c6fdc44f6ce6b4324c8147c7b1ce992e3e614ac80bc316d99765d49cb912fd9c8817c6f93006ef786879c66c5b19a62d37ea7086cc961140b8d79c39580ed74f6d771fd0052b0d232bf68949a31eb8b2fce3c8d1edcd687339111e08f2330e2023767531bd176cb8279cadc90bac355f0a47dfee1e5c6a28a1e34d0b7389521ef90cf4002edcd8a11a78fdec00c5facb0f2680fd2bbec7e6841ac11862c02a5536e1d38339715d6a76882425f92052ea7802f9822615b276f042e7d70ecc452d9f5115c77c6756ddeb9e85a55eac34f04747b89e2b1fc8a757d97306fb78a4b06109a78b8a65193c7bbf493fa0a0446287a771c6fe0e0123b93add2f55a050a0aadc40c0d8e00ef0be38bce567e7b06041d2ae2a0c9ae06ab4a359cf8ac584f9bb0745c50351cf56fe5"))
(cfg
  test
  (define kat-f4096-ab : String
    "460b4d0d6106ca566484b8be35de5455c5837c77f943e4cc1f3bb495b437c3161e3334ef590c5ba6ccfe187c28325d53c7ef609ab8a90804cd1e3a6cf4f7563be40942ef73bf41ab5bad4409b7de572e36096c1b5712e023f220edff96d76a2f38a589b57e52b7745fbaed2a01deb852d6f6c6a67202c541935d49bfa65da75dc9f69b3508bc0d72953b144242ee019ea7673944e78b7da25fa2f30522c68a8cc143a5b48d3aa96fd7ff6d5139d169aef0e5134e9aea9d87d5bfc097b9d40771b23b23e84ea7e166a874a9c3066c017ccd73e58cdf1a09b4bb78767841dd927087bcf21fe07f75b5dd00529a6ea47417326e3e3c6ebb9da35dd07b4eae32b7225abfd56d4eb67dc82dc50adfcadf62efd915e0d0d398580a3761df6b09c937dbf80800613ae9cb32b74bf0c32584f01824263472e617e15e68b78c30ade3fde1de8f8cb17f3cf0f4c879929fe31559e76bdf29631ff2d5da006d059ab24b99157ebbf36749afeeaa61491fb09fb642b545b83e21cce314401fc54babb0ebba27becd02dd403c06daa0aef6f46e9d9ec6a6db8519aa8118f25ca9f480ca23eb2bb09425a92b913da42549e10770c955160ff355eb4ebb653178ba23f98d170e95614050d9364686e1424044c4118b4ef0124a4dc0bc4179c200f9a99ebb657e9c614ef585329b539ff24f243d69a98a87a528d554b96b40bb0c095c67d4236870"))
(cfg
  test
  (define kat-f4096-dense : String
    "b564dd1a0853520b7f1f1c627ce6b72ae069a595570cc256d46b41e76ebcfbe714a5db58e18e8ab1c937782e60f6d9115188b1854f123d82da405d85c9292fe7a2e345b2d473c379d33dee8c9e75d63048b060bf8fdfcccd461c9747ddff878fb4b173587eafdf0bbe93d26b55f7ed4f2bfb65c372ede05488b12112f4049a6df0bff9c9142339e256dd1b1a42ca0ed62c9b4fcd50ce002fefa215a386344635f3eac0a32fc1850c017eaf504c132085a979ec634a4aec7611725f87c56e2dd2f45e4de00285b0fca1afe4df49b8f5fe9cffa6d445fec7d2aa5ab21736340d17b870740fc144f5d9f7d1743a37ec525a2c187307d5c772aa3fa72544e7d7015c7ae97aa52461e0e53f156b21322e744ed85209a6138096446010ac0a873794e7383602d4e447288266aed6332f4f83fa3f7f868a32102754685c6d39b3909c446cbde6a2fca02577f1123a8942fbe362395f828f1d39c0505f317ba57b3b3ce78946f7f41bb17385e1f4e01a98e752c61d6b75b4cb86922d0c3edfbd156323b2df04d15fc420cfdbfe9cf2e0d052b45e3c794bfbff14ca0cf3b39ed521a81ce18274e18eb96ec056de92ba78382b573cf465c8e6f60d005353cb152b06f4371f6b8bf8363989a38731f5fbdce7da1bf3a8be6daed2753de0866a68aec006229de044e310f224d839ef843acd492dfb5ff37d255766f21c0cf39fea14dfaba0f6"))
(cfg
  test
  (define kat-f4096-a-dense : String
    "0d521365d89af8fb971813e53a729396813413026b29cd3de3b60d06c4e4ee613bba64c2bf65c283af6a358359d9a167c79c809844caeb6896141bea7ac3ad47459d453907f430012fe0e9d23de500874438aef4fc625bd32d86bb60715588e284523dbf302f1a68416e560cef4230f0bd9ebeea5fd7643685f19403ec793d1919b90eae7691e671cd2831443afa3ff5a72e95d8b69c0c66dc2f7663565f01b6d641b6f720ccd65bad5d68550fbc6078dbfd3f9ff6bbdb79d61d4958ab3a5f5f7bfc25cf2b968c474f49196491595ec47732aac68a3f3fe44396939fcb9d5ff076c9f16f59ccd36d07a6c69c3ca35af59fe90c6a5e7311c034210181f3704d2d5e26c7fec4a476f0d84e2c674439a73735e1b20bdfeb1c2314792f6e95422d6325a0a490f5cc209eeeb3bfcbf43243b655165374fb5661fb177753e98a4f4be7d65cef48f6aae273b9e1c536ae8f4c94da48c0170b19017f15bf7368f9f17709d60863f8c00dae3dcdf3a2bf1e3513ad224bde5613943116891cceac78336431a6ba009b35d739630f802bf90d5d5ca9a319f5f5b0d14600d5d675bdc5c1dc8e2342bc4947b46948a61546958941ab4518e8d5bdd0f88f1a399b52ad5c01595dd6ae6bec7015009c0558797a944a9590b9b45072bba6237c81bf6feef8ccff71db9ec03fdb4bbf5a7d704e5243be497467ffef57da14c7b0f092a367c6405cb2"))
(cfg
  test
  (define kat-f4096-a-max : String
    "39de09373440e3a63244260d230bacde1436483f7933fc02258a85b24dd1389e4062ee57f1618392d6eae047da1fa50234af93265556f946c9a57a60219398314f496461544b07162c3c15dd3cb23a474621c46a7b970dfae403ee88432bdafaa5c46725cc283ca2e8d113c038b7ac5db152a71a7c98a61d6d350bce2e102f7321fe2862ed4f26bd50432b9fea3685bb7bfc65f95f0149e0ba9ecac14bc79c3cc7cfa21a32e9c1076f871c85d783fdd3226f4562e6564b0deeaabbd02d30877b1fc95f411da54650a271ce592b122105d475f562274d4d220227bc2a74d98975af7a4feb2141369ec8f0cc9d19e68fd0c88d9d95324b1f7d494fb1540d9c409c4b84f3182e16c41512b5b2bbf3ab77c61adb1996f4dd3f06cb2f0d9a63c0b2575fedbbaa84e47098d3729bbd42407142860c3bd307419379876f41441cca271abd5d4a6beb43bdbbeb20d21986f1261344b4c6b6c2a48a85e6f2bd80f56c394b01f9e74a57024ca114a498fa53d2757dfe5831d04056fc03c48f54a514409d42b241bf48208ddccad433324e7a20bb9e1e874f895264d2d87538178f8e2dac2654aa8566ff3cd72132e6e31672b7507eb911b3feac92611f9871507e17bdc354599ccfcb6ab20cfeee3fe432415484565fe1df5e2890f0cae2ba96856350aac89d79a07b3b5b1c2c5e8ab0b00f6d8853af7245808fedc762e3788ec74f02f2db"))
(cfg
  test
  (define kat-f4096-a-inv : String
    "3b577fde7aa13b61e0b597c3ce683b7610af9fa9553c65504556724e9d12ff53820bb2cace10f9006a4b54ada82e4e88f1e22fed93b955a15a0aee191b3085870778a7e8c3a92eb76b4d6de4d4c76522dfc5db19c3750d275856982a508e70b55c6e95d02bff1001357d62e1d5a7b144fc29c7525e562126ed6ac3f6f4cf4b2351c3572be3223beb5e9e241deed04674053eb22e25e9ad3e4320640db45803f75a59283771a0bcdeca9c57d63d86fe4195ad3694fdaa3e88ea6a32e06b6fa2d6a300673e2ecc01f5a3b23ddedbb6409a664763030f157cb79ff7485baa053eb6665c3610104aaf7b3aad15b2447d0ac5cccfc98e88382b8b85324f8c7168afaf2267982c62fba1676a355f52a679ab3d8bb5f0ad22a88f894cc71be88fdfc2fd432a54aa45d498eec2601d2e5cc1d2634b9776967b8b7031f5ba0f7159322e59d1b720acd5dedb73890ef680d82cfff70b2fa370de526e4bc6e8bdab8622172f8a24137d570a7e0ce8bbc4c435b7b23587e3544a2faa369cbce317a3d9ef8b3fa442d9a7ee86f8d01b1eb3b159b4e38618d9995329bab849e5c961187c99fa0a5dade610a90e878ab8730cebb3d797dfa1795a75f4bf1439003400cc6f592d399a62b598badb4c08bb6c43c48bcb4227fb21df10d277d968d0f9047ea488d634b80866a0f503775c18458b8680d2cb5d49ed268b846aa7f2729249d6b986ee5d"))
(cfg
  test
  (define kat-m8192-n : String
    "cebfe6ff1ff4edd6f4c0153c54c1062283a3ac955809573752d71d55d8a065dd83e3d5fb4dca6c56dff2334f31b73a956783267eedb2c01d5dcc6c0ea7b5ee597d1d0f804786427e4b57e30d074ca643cf8dabe7effd12e90e93a9008003ef1080f844b89fd92432bdcd13ce4e70d879a66f7e4c5202428076f0fd6323a6b083d999fe989454fbedc83cc7e0470fd7f4fd1aced5e7255a81400f8c9b04343681cf8de8157c4a9010d8d2fb341b514cd2dcbf2e7ff0a1103481de73c5591c34e1582ab162f2e1847aff317fc09708ced3babc966e855b41d8f431a0b989b04dd53b01dbd2ea6c51c1292c359c80cb111b2176e3f802c62f5dfd25cf97dc02ae1a80e0afcf62b1893ed9981b415c8577070d31380cde5c95f0d379c8835060a3e8818b1b13457f2776fbdc907a4338eb251ae9f781fc7cb9a550b5fa156d54efee48521d42d75848726d7e76ec2aa0f0af8ae94a99c1890f48b45cf97a2d9ef63e1fd6fb01c74365058b98cb65511c7733d1bbe264079c28b1227f7a25a4d0d8386ef69661b280af102a89763765076809b289cd820c34e0f4ad356593b90abeb78e18533ba175c56d99e64892e0f5df700cf1dac71c9d3c16755ca38c98a35a4fb7986558a3c27c488fad65d104febe9902ef74a7559f171cdddee0d098c739b0a16ab9a97f19321302643b82ef9d488f1a165732d02413bf3ea45831e8caaaf1ecf61eae00126ca557c1a7be435041494236b6a0c293c10218934810ab1d49808505d9ea5e22707c34dbb0cea92cf39c20bed2a28a299e4b1fdd9267162498da7aecfc6707bd11fe69e3197a84f6786b94e10894d2f32d47d0c9fc2ec7ff31ce2e94e5a0414f2bb106d242dc700f651d2016b692da357846e3b3db610d13e1f3b515598ed7bf36026d112edfbca7cdb51a53d91dd4c5ef0bee08588864e4d4a4893a5c652a75f1bc848fa4796371ecdf3429b593b8bc70b4f157aa3fe5cb64382a96a3b6cde91a0042d18c24686cbaa6fb74b5cd196f2901cccdc14c3c20b4b7a16ba66dc4917928b0aa2d1d42d1965cedae372ab3c293719e32c5fa541c76bc544567fead45bc325ff2eda76916618d31ba6b8c8619e46c2145ecf679aff9363dc149e1c6937c6a49dd6e97ea9e139814aa9d5508b18630c463f9afb8683eb8d7612b0848014bd93ebf15d9540c602a7420bcd7ff1e6800aa7995284c30d3d03359ca12114d2960b166c1691d0a9b79fe56f66899a35e7d4f95c19e1279364e38ca83f57ee137b0f80b43490f0bdc17fdaad108dd4b9c51011f20bb54f6ad12eef908fd5fe7f4f126765b8dcde1f5aa06156f8208aa5c626ac24a918ef72c619a5dbe66b7767a17071fafe9b33cc50fef19b0d0c1de4abe568ffba5adb3d7ab89e632e2d95ef22b701024ad8880c828698a80fdc82f2ecf3d45628cf247c22b"))
(cfg
  test
  (define kat-m8192-s : String
    "3ffd531e2e50f83690b331e913f346543ad75f3ea694cf2ca2101e824c9771ecb65ca9c2badb5e959c4fc9e9de28a205fd283ed8222675b50c70938c86a8bce68eff50717d6f9999c804448e5964b5be3a0028b10eda10a8768e1e2d0432b65b4bfacd3dfaf1111351e8083478bc78ae94afef3f84e098121c9dbbf1e191cffe8dc381b073a402fb607e55851c598dccfaa079893db3a03984689ab24c045ead0fba64ed5fa337cb3c5e8a98b1a190b9f5c127fb6a41d99c030afa179eb2e7c772da6c5f785ce59c9ae1f38146750795e5871660067c2ef19969a06c6246e11a032a447d0758f64c7076fa7f74a8f644dfd742bbb70ee420a069f1673c984727c3bdfd9851e8db68c9f07bded2d6a2149ae1275f8d809223a3a5b7d0c805f2724c2cafb1b38278b01c3a590f2e313791fff242e8915d99f5dba4395956dd342f233214c5dc7acd5c5f55aaffc46348d283b20c4160f823042d22394555d694d95be1c432ec2bf928afcc2eddf61c6048f9382602f6d5ecef94e23e12a9936b8dffc5775d8a6511436ebb6af798edbb51ed2e8b7e5fddcdf24406da165b35073e52424ed79b395cb143d38d318c3cd429861e92d4bc4e80aeaff6cb40c0a557c942135d835768e20822ee07df08f6630f6fdc5b9b4e2998be4fc5a52d1088a5795f3c2bb6de18754c00c46ef7540b74d159edb87a1c75d1374782976bcee61799e8842825067e24268e901a5ae5d3ff8ad6ecbb3118ef62cfaa7ded9d5f580cc3c70a648f7f7a9230a53a5a078c16b126504410f8f538ea504663bec8d8a784c22372054b9d0dc1e899bcff44ab43a761916f0b251f250e25e732f08cf737a5b1e750e4934bc41ba7d5c89f0bb48ab228f2d009f7fc8195b48c89610956ded58ee6360834964250c5db177fc3e6c2ea7543408f489988d5fac2ff84a1c86b0a614104db4999150acd60b1669faa2962fbdb90cf6816c8dae7afac80e7ab628ff36f95a6cb2f39411156b3114e17c4b78363fae856af79ca4caf62f78da3c7a786682c69a30b1ff26ac0d6d80b4dfe7ee437fdf97aeea8f5d493cafd58da1a24f8290e624a5b975649f1a5c964efd3bbf0f8452a0c9aa396dda64c418974c0e1470064fa1ee1647032435c766b230f55f3d384ab2a32b6e8c28710bfe1567ec50f1f9556dc189d51b789cd0fed71d1ee2511e4d856ea65a8ee2a1160ec8a4d6afb3c901dd819979deb11e51246bc0e934e772f861be905eebe0e0321f8609bb9fac26dd946889082a3af41f77af79cda8cc125ee0960563a2768ad360dad3df0f191d9a850f170ceecfeb6835e6143c2c12e9097e878c727c437e8f22c472d85c9da9e2f933b8559e53d514f2eec7f04132c21b9226e0d5db01e889ebeb7b78204504323dea50e6338c47af7ebcab8f7b65d27a0758450c2a8277b0b7232f959e0"))
(cfg
  test
  (define kat-m8192-m : String
    "33b5b4c713c5bb56848063d582a4546203494adfd9d1581899514c0eb320eb785a06fc59058b3e20bfe08ec42c48eb3c6c95295c816e08ce338dd5e71b59af5c96bcb976d359e1b32b4f8bf6678d467822517b72351b5fc3a595bcef2880e7b7bcb17b153f31c46b0c57768a35abe3b8a663cfc7f2702ab8ecd49fa284a2b7d23984d968084803f04acc7d3d9be4fca685ce29d3bd732bd33c6a3a2b4b8aecdc1b248adae0fc562c9e4eaeaf58608480f2bd6a0c8768d80a6473d92b0363965059a5838f75bbdf6bf711fd6b60ef9f82427d63609ec8bca3c89f41abff714b124e10d4781b5be086b6fdea977cc24083d191c64c1c6e2aec19b8542dee99bae3477f3844fb2331ed353cfd29dc19518774b7b12ee0659f87051d9f7ce99c68234d5393ff87a2faf3e4f875f2c0df12068325f640bd8113ea7450fb53383087c9feed1c34bfbbf960bc0ed788b88da56b9ffd002a53f396884d573ea9a618069f071181491c6a647f4dc3f84a26e3f4033f49b776d4ec84821435ada79a4bc0b872a6a92c8589af799372ed60554ec90d1da640940e67a928a9c4c0bd5f209370ce7a7d0ca22e904ae7dfafb9faf585bb0de591278c95cbee14a7a93c205f403076ff98682bf95706101fad3ff0fbb0d398586460dc8ca4d4e34a9746cf18b7b21ff1a35f16fbae309085a9d2ada775301cde06726ec7d23cd62aeaa23e4a169f65ff8cc7c0f96bb0b944323476add8e9ce380b532d3fc3ca92bfef0f13c3fb60d54d5547f9038b11dac57020621b1627b828e11f271887014ff5b7135a6a4556210d3ddc7397be3ae27391c9ac8521906d09cacd0556957f4e673a65d7dca4fe342ac946953e8e4ccb7cd2a7b666803fb755c13de85a0ef1e6f6c12fa0c666a7309229e062c466cb4c3e1a3856bec69c10a8bb6f47db238015d66881344634f011cefb73f66a5934529bc32c8a026c1bc50e428b77550348213273e54d61565024e86a4899a03145a49e14589da89c0b96a014d65242481980f3ec4bf9027d8f1ce5883289e6eaa2592a853d51ee7ad808082eff076d932907269398da80cee03f8d297ff5d2344bc45d62fd74d1e0fa642206faa1f842d6a4047722297651bc9fbb105d95c5bcee27b26b45f50c2c2a0e5435c664240e5eeb4878d3098def2e8774dd49cf0d07c64967862e492fa96f99d5ef937ab1700733de169bedd63545c91b5cc9b6b3c58a17a3d4342bcb452317a0ed09ccea3d6e77239d1c97ca1f94d2fa13d36b7fd66a9190a786ef418053e77234ccfe3dd4bbbc8cae5c65026edc656493c56d087306997a5a66ed037c085d4583bd7eac9174b81aca6e628edc3cb2968141f9e987fddceba0c264a49b647c2d257519e9ae34116e9111fadffcea816fb0bf4cc15f2de2871688722aa10b70db7f8ed00a964560c68df30914de38"))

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

(test
  crypto-rsa-arith-factor-4096
  (factor-kat
    8192
    (& kat-f4096-p)
    (& kat-f4096-a)
    (& kat-f4096-b)
    (& kat-f4096-ab)
    (& kat-f4096-dense)
    (& kat-f4096-a-dense)
    (& kat-f4096-a-max)
    (& kat-f4096-a-inv)))

;: The full-modulus fault check at 256 limbs: s passes and is released at
;: 1024 octets; s-1 and s = n fail with the same Montgomery work.
(test
  crypto-rsa-arith-release-8192
  (let
    [class : RsaArithClass (class-of 8192)]
    [n-bytes : buf.ByteBuf (hex-bytes (& kat-m8192-n))]
    [e-bytes : buf.ByteBuf (hex-bytes "010001")]
    [s-bytes : buf.ByteBuf (hex-bytes (& kat-m8192-s))]
    [none : buf.ByteBuf (buf.with-capacity 0)]
    [key : core.RsaPublicKey
      (match (core.parse-public-key
        (buf.as-bytes (& n-bytes))
        (buf.as-bytes (& e-bytes)))
        [(OkRsaPublicKey key) key]
        [(ErrRsaPublicKey _) (io.panic "public key")])]
    (with
      ([ws (workspace-of class) close-workspace]
        [n (limbs-of class (ModulusWidth) (& kat-m8192-n)) close-limbs]
        [s (limbs-of class (ModulusWidth) (& kat-m8192-s)) close-limbs]
        [m (limbs-of class (ModulusWidth) (& kat-m8192-m)) close-limbs]
        [bad (zero-of class (ModulusWidth)) close-limbs]
        [modulus (key-modulus-of (&mut ws) (& key)) close-key-modulus])
      (test.assert-i64-eq (limb-count (& s)) 256 "256 modulus limbs")
      (test.assert-i64-eq (buf.length (& s-bytes)) 1024 "1024 octets")
      (let
        [pass-work : i64
          (release-count (&mut ws) (& modulus) (& s) (& m) (& s-bytes))]
        (test.assert-true (workspace-wiped? (& ws)) "wiped after release")
        (test.assert-true (ok? (limbs-sub-small! (&mut bad) (& s) 1)) "s-1")
        (test.assert-i64-eq
          (release-count (&mut ws) (& modulus) (& bad) (& m) (& none))
          pass-work
          "fault work")
        (test.assert-i64-eq
          (release-count (&mut ws) (& modulus) (& n) (& m) (& none))
          pass-work
          "out-of-range work")
        (test.assert-true (workspace-wiped? (& ws)) "wiped after fault")))))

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

;: Montgomery work of one Miller-Rabin round of `base` over candidate `m`,
;: checking the verdict.
(cfg
  test
  (define (miller-rabin-kat
    [ws : (&mut Workspace)]
    [m : (& str)]
    [base : (& str)]
    [expected : bool]) : i64
    (let
      [class : RsaArithClass (class-of 2048)]
      (with
        ([p (limbs-of class (FactorWidth) m) close-limbs]
          [x (limbs-of class (FactorWidth) base) close-limbs]
          [candidate (candidate-of ws (& p)) close-candidate])
        (probe-count ws (& candidate) (& x) expected)))))

;: Miller-Rabin verdicts from an independent reference: strong pseudoprimes
;: 2047, 3215031751, 2^32+1 and 3825123056546413051, Carmichael numbers, and
;: primes and composites k*2^s+1 whose s falls at every window position and
;: in high limbs, up to s = 1000. Every round does the same Montgomery work.
(test
  crypto-rsa-arith-miller-rabin-kat
  (with
    ([ws (workspace-of (class-of 2048)) close-workspace])
    (let
      [work : i64 (miller-rabin-kat (&mut ws) "07ff" "02" true)]
      (test.assert-i64-eq
        (miller-rabin-kat (&mut ws) "07ff" "03" false)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat (&mut ws) "bfa17dc7" "02" true)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat (&mut ws) "bfa17dc7" "03" true)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat (&mut ws) "bfa17dc7" "05" true)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat (&mut ws) "bfa17dc7" "07" true)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat (&mut ws) "bfa17dc7" "0b" false)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat (&mut ws) "0100000001" "02" true)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat (&mut ws) "0100000001" "03" false)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat (&mut ws) "351591274f9af9fb" "02" true)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat (&mut ws) "351591274f9af9fb" "03" true)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat (&mut ws) "351591274f9af9fb" "17" true)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat (&mut ws) "351591274f9af9fb" "1d" true)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat (&mut ws) "0231" "02" false)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat (&mut ws) "0231" "05" false)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat (&mut ws) "0451" "02" false)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat (&mut ws) "0451" "05" false)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat (&mut ws) "06c1" "02" false)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat (&mut ws) "06c1" "05" false)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat (&mut ws) "22cf" "02" false)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat (&mut ws) "22cf" "05" false)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat (&mut ws) "05" "02" true)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat (&mut ws) "05" "03" true)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat (&mut ws) "61" "02" true)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat (&mut ws) "61" "03" true)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat (&mut ws) "0101" "02" true)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat (&mut ws) "0101" "03" true)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat (&mut ws) "1e01" "02" true)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat (&mut ws) "1e01" "03" true)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat (&mut ws) "010001" "02" true)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat (&mut ws) "010001" "03" true)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat (&mut ws) "c0000001" "02" true)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat (&mut ws) "c0000001" "03" true)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat (&mut ws) "ffffffff00000001" "02" true)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat (&mut ws) "ffffffff00000001" "03" true)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat
          (&mut ws)
          "7fffffffffffffffffffffffffffffff"
          "02"
          true)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat
          (&mut ws)
          "7fffffffffffffffffffffffffffffff"
          "03"
          true)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat (&mut ws) "4800000001" "02" false)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat (&mut ws) "4800000001" "4638ecf3a6" false)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat (&mut ws) "01d800000001" "02" true)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat (&mut ws) "01d800000001" "7ba89d3cda" true)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat (&mut ws) "070000000000000001" "02" false)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat
          (&mut ws)
          "070000000000000001"
          "03b894563c36b38826"
          false)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat (&mut ws) "190000000000000001" "02" true)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat
          (&mut ws)
          "190000000000000001"
          "088ea827b6a35bafe5"
          true)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat (&mut ws) "70000000000000000000000001" "02" false)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat
          (&mut ws)
          "70000000000000000000000001"
          "19c0bdb3748e7da9227039c4aa"
          false)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat (&mut ws) "0a50000000000000000000000001" "02" true)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat
          (&mut ws)
          "0a50000000000000000000000001"
          "088a8e06df287924c50a6d0619f6"
          true)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat
          (&mut ws)
          "028000000000000000000000000000000000000000000000000000000000000001"
          "02"
          false)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat
          (&mut ws)
          "028000000000000000000000000000000000000000000000000000000000000001"
          "0275c6fb276ae5a320e8177f98b9c1ca404dd6bd78cb3aae9ccf358001ecfaae72"
          false)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat
          (&mut ws)
          "d98000000000000000000000000000000000000000000000000000000000000001"
          "02"
          true)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat
          (&mut ws)
          "d98000000000000000000000000000000000000000000000000000000000000001"
          "876edf9058faa7efe39318cbf32f3ec1a143e272bf566fb1b46662f644a3abe913"
          true)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat
          (&mut ws)
          "0280000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000001"
          "02"
          false)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat
          (&mut ws)
          "0280000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000001"
          "01db4587fb103130182f069bfff002efe34225fd37a0a883a222893691230ae1bb2bd175b89cdb1f44497e49411d8ca397bff6828b3dea8dc20c7be9b1e470cba9"
          false)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat
          (&mut ws)
          "d480000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000001"
          "02"
          true)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat
          (&mut ws)
          "d480000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000001"
          "22fb1aa41ae568cc07bbc34a2fa7530b56f219309e49770ea1c186ca6408269b96fd1a1e7ed968487c19bef3a690d4d21fd33e815fc7370ad48cfc04b0be6e1f11"
          true)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat
          (&mut ws)
          "070000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000001"
          "02"
          false)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat
          (&mut ws)
          "070000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000001"
          "c59e6634f5b6129ce23b5a3409813734491c85dd0108216d7f89987daa2f3ba086a93b48290681625d24c4ba53194c89e7b57926a679524bd018b0170bae809a0886d6e1276c09f93a2c7b17fafb433f62f07f76e2f9d1ac83170b2f7a051f22e2b21597edf06c04479ad7aabf4934c2b41217d359110b2479e8387994"
          false)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat
          (&mut ws)
          "0d0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000001"
          "02"
          true)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat
          (&mut ws)
          "0d0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000001"
          "060c1c9d5cbde475349e2c57c4c2b524e6ebaf07d350014425789d0dd8506520038bbd54c91a2432ef99a26c3ecd4ff8cfa5092f5282fab5a19e82b91658ebdecd2a299b921b0453751fb85c91a781eb6f67cbc6ec2e28952e11fffea73421080cb35f810bb0d5b1b7ba43da779f6951fe2f4387cc4f4a94dc8dbf480f93"
          true)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat
          (&mut ws)
          "b58d9019611b93f6d750729d88af7b811a280d639f8e607e649a315892865aeb5b7941152a70f1416c1c52440498d119a62d611a7ad9617d8c4ae2df9746f9ab9f2193b84d2bbc8ea235922d816b7a1d18f27f91b0e5d1c98dd6387c402dfadde7208268c0a25c0e1dc56f4c79b8794d18ee9b3e7059b96e405877e646fcaeeb"
          "02"
          true)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat
          (&mut ws)
          "b58d9019611b93f6d750729d88af7b811a280d639f8e607e649a315892865aeb5b7941152a70f1416c1c52440498d119a62d611a7ad9617d8c4ae2df9746f9ab9f2193b84d2bbc8ea235922d816b7a1d18f27f91b0e5d1c98dd6387c402dfadde7208268c0a25c0e1dc56f4c79b8794d18ee9b3e7059b96e405877e646fcaeeb"
          "85a377658c94f94c9c60150d3e69c443c31f29108be518ff83f8df24d86047e4f0f0aa9013a058884533a67b256e566d2d107d7fc0940a1b43bb97d9055ee2121f7b4eb117cb2784e657c7f3c5c2d045358d91257b8afb7afef052b96dc5845aa6d64853c761cbcb27915ff14cde746484bb92265ad803033c1e0281f5e7fcf7"
          true)
        work
        "fixed round work")
      (test.assert-i64-eq
        (miller-rabin-kat
          (&mut ws)
          "b58d9019611b93f6d750729d88af7b811a280d639f8e607e649a315892865aeb5b7941152a70f1416c1c52440498d119a62d611a7ad9617d8c4ae2df9746f9ab9f2193b84d2bbc8ea235922d816b7a1d18f27f91b0e5d1c98dd6387c402dfadde7208268c0a25c0e1dc56f4c79b8794d18ee9b3e7059b96e405877e646fcaeed"
          "02"
          false)
        work
        "fixed round work")
      (test.assert-true (workspace-wiped? (& ws)) "wiped after rounds"))))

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