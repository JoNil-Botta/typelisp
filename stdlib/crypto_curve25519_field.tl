;# Internal GF(2^255-19) arithmetic. Handles point into a single borrowed
;# workspace. Coordinates, offsets, loop bounds and shape transitions are public.
;# See docs/curve25519-field.md for bounds, workspace layout and alias rules.
(import stdlib.crypto_secret as secret)
(import stdlib.crypto_stack_scrub as scrub)
(cfg test (import stdlib.test))

;: Handle to ten tight digits inside the active callback.
(defstruct Tight
  (words (MutPtr u64) (:opaque)))

;: Handle to ten loose digits pending a carry.
(defstruct Loose
  (words (MutPtr u64) (:opaque)))

;: The canonical decoder issues the admission mask.
(defstruct CanonicalAdmission
  (valid u64 (:opaque)))

;: Aligned callback storage, with scratch disjoint from external operands.
(defstruct FieldWorkspace
  (base (MutPtr u64) (:opaque)))

;: Width of digit index, alternating from the least significant digit.
(define (width [index : i64]) : u64
  (cast (- 26 (bit-and index 1)) : u64))

;: Largest tight digit at this position.
(define (digit-mask [index : i64]) : u64
  (- (shl (cast 1 : u64) (width index)) (cast 1 : u64)))

(unsafe
  (define (add! [dst : Loose] [a : Tight] [b : Tight]) : unit
    (unsafe
      (let
        [i : i64 0]
        (while (< i 10)
          (ptr-write!
            (ptr-offset dst.words i)
            (+
              (ptr-read (ptr-offset a.words i))
              (ptr-read (ptr-offset b.words i))))
          (set! i (+ i 1)))))))

;: Add twice the corresponding digit of p before unsigned subtraction.
(define (subtraction-bias [i : i64]) : u64
  (*
    (cast 2 : u64)
    (-
      (digit-mask i)
      (if (= i 0)
        (cast 18 : u64)
        (cast 0 : u64)))))

(unsafe
  (define (subtract! [dst : Loose] [a : Tight] [b : Tight]) : unit
    (unsafe
      (let
        [i : i64 0]
        (while (< i 10)
          (let
            [bias : u64 (subtraction-bias i)]
            (ptr-write!
              (ptr-offset dst.words i)
              (-
                (+ (ptr-read (ptr-offset a.words i)) bias)
                (ptr-read (ptr-offset b.words i)))))
          (set! i (+ i 1)))))))

(unsafe
  (define (negate! [dst : Loose] [a : Tight]) : unit
    (unsafe
      (let
        [i : i64 0]
        (while (< i 10)
          (let
            [bias : u64 (subtraction-bias i)]
            (ptr-write!
              (ptr-offset dst.words i)
              (- bias (ptr-read (ptr-offset a.words i)))))
          (set! i (+ i 1)))))))

;: Sweep left to right and fold the outgoing bit-255 carry into digit zero.
;: The last two sweeps absorb the first fold even for a maximum product.
(unsafe
  (define (balance! [dest : (MutPtr u64)] [src : (MutPtr u64)]) : unit
    (unsafe
      (let
        [round : i64 0]
        (while (< round 3)
          (let
            [carry : u64 (cast 0 : u64)]
            (let
              [i : i64 0]
              (while (< i 10)
                (let
                  [value : u64 (+ (ptr-read (ptr-offset src i)) carry)]
                  (ptr-write!
                    (ptr-offset dest i)
                    (bit-and value (digit-mask i)))
                  (set! carry (shr value (width i))))
                (set! i (+ i 1))))
            (ptr-write! dest (+ (ptr-read dest) (* (cast 19 : u64) carry))))
          (set! src dest)
          (set! round (+ round 1)))))))

(unsafe
  (define (carry! [dst : Tight] [src : Loose]) : unit
    (unsafe
      (balance! dst.words src.words))))

(unsafe
  (define (multiply!
    [dst : Tight]
    [a : Tight]
    [b : Tight]
    [work : FieldWorkspace]) : unit
    (unsafe
      (let
        [i : i64 0]
        (while (< i 10)
          (let
            [sum : u64 (cast 0 : u64)]
            [j : i64 0]
            (while (< j 10)
              (let
                [k : i64
                  (if (> j i)
                    (- (+ i 10) j)
                    (- i j))]
                [fold : u64
                  (if (> j i)
                    (cast 19 : u64)
                    (cast 1 : u64))]
                [shift : u64 (cast (bit-and j (bit-and k 1)) : u64)]
                (set!
                  sum
                  (+
                    sum
                    (*
                      fold
                      (shl
                        (*
                          (ptr-read (ptr-offset a.words j))
                          (ptr-read (ptr-offset b.words k)))
                        shift)))))
              (set! j (+ j 1)))
            (ptr-write! (ptr-offset work.base i) sum))
          (set! i (+ i 1))))
      (balance! dst.words work.base))))

(unsafe
  (define (square! [dst : Tight] [a : Tight] [work : FieldWorkspace]) : unit
    (unsafe
      (multiply! dst a a work))))

(unsafe
  (define (multiply-121665! [dst : Tight] [a : Tight]) : unit
    (unsafe
      (let
        [i : i64 0]
        (while (< i 10)
          (ptr-write!
            (ptr-offset dst.words i)
            (* (ptr-read (ptr-offset a.words i)) (cast 121665 : u64)))
          (set! i (+ i 1))))
      (balance! dst.words dst.words))))

(unsafe
  (define (reduction-bit [a : Tight]) : u64
    (unsafe
      (let
        [c : u64 (cast 19 : u64)]
        (let
          [i : i64 0]
          (while (< i 10)
            (set! c (shr (+ (ptr-read (ptr-offset a.words i)) c) (width i)))
            (set! i (+ i 1))))
        c))))

;: The bit carried out by a+19 selects the canonical subtraction of p.
(unsafe
  (define (freeze! [dst : Tight] [a : Tight]) : unit
    (unsafe
      (let
        [c : u64 (* (cast 19 : u64) (reduction-bit a))]
        [i : i64 0]
        (while (< i 10)
          (let
            [v : u64 (+ (ptr-read (ptr-offset a.words i)) c)]
            (ptr-write! (ptr-offset dst.words i) (bit-and v (digit-mask i)))
            (set! c (shr v (width i))))
          (set! i (+ i 1)))))))

(unsafe
  (define (select! [dst : Tight] [mask : u64] [a : Tight] [b : Tight]) : unit
    (unsafe
      (let
        [i : i64 0]
        (while (< i 10)
          (ptr-write!
            (ptr-offset dst.words i)
            (secret.select-u64
              mask
              (ptr-read (ptr-offset a.words i))
              (ptr-read (ptr-offset b.words i))))
          (set! i (+ i 1)))))))

(unsafe
  (define (swap! [mask : u64] [a : Tight] [b : Tight]) : unit
    (unsafe
      (let
        [i : i64 0]
        (while (< i 10)
          (let
            [x : u64 (ptr-read (ptr-offset a.words i))]
            [y : u64 (ptr-read (ptr-offset b.words i))]
            (ptr-write! (ptr-offset a.words i) (secret.select-u64 mask y x))
            (ptr-write! (ptr-offset b.words i) (secret.select-u64 mask x y)))
          (set! i (+ i 1)))))))

(unsafe
  (define (zero! [dst : Tight]) : unit
    (unsafe
      (let
        [i : i64 0]
        (while (< i 10)
          (ptr-write! (ptr-offset dst.words i) (cast 0 : u64))
          (set! i (+ i 1)))))))

(unsafe
  (define (equal-mask [a : Tight] [b : Tight] [work : FieldWorkspace]) : u64
    (unsafe
      (let
        [x : Tight (Tight work.base)]
        [y : Tight (Tight (ptr-offset work.base 10))]
        [diff : u64 (cast 0 : u64)]
        (freeze! x a)
        (freeze! y b)
        (let
          [i : i64 0]
          (while (< i 10)
            (set!
              diff
              (bit-or
                diff
                (bit-xor
                  (ptr-read (ptr-offset x.words i))
                  (ptr-read (ptr-offset y.words i)))))
            (set! i (+ i 1))))
        (bit-not (secret.nonzero-mask-u64 diff))))))

(unsafe
  (define (zero-mask [a : Tight] [work : FieldWorkspace]) : u64
    (unsafe
      (let
        [x : Tight (Tight work.base)]
        [bits : u64 (cast 0 : u64)]
        (freeze! x a)
        (let
          [i : i64 0]
          (while (< i 10)
            (set! bits (bit-or bits (ptr-read (ptr-offset x.words i))))
            (set! i (+ i 1))))
        (bit-not (secret.nonzero-mask-u64 bits))))))

(unsafe
  (define (parity-mask [a : Tight] [work : FieldWorkspace]) : u64
    (unsafe
      (let
        [x : Tight (Tight work.base)]
        (freeze! x a)
        (secret.mask-u64 (ptr-read x.words))))))

;: Consume a little-endian bit stream, ignoring the final unused high bit.
(unsafe
  (define (unpack! [dst : Tight] [bytes : (Ptr u8)]) : unit
    (unsafe
      (let
        [buf : u64 (cast 0 : u64)]
        [bits : u64 (cast 0 : u64)]
        [index : i64 0]
        [i : i64 0]
        (while (< i 10)
          (begin
            (while (< bits (width i))
              (set!
                buf
                (bit-or
                  buf
                  (shl (cast (ptr-read (ptr-offset bytes index)) : u64) bits)))
              (set! bits (+ bits (cast 8 : u64)))
              (set! index (+ index 1)))
            (ptr-write! (ptr-offset dst.words i) (bit-and buf (digit-mask i)))
            (set! bits (- bits (width i)))
            (set! buf (shr buf (width i))))
          (set! i (+ i 1)))))))

(unsafe
  (define (decode-rfc7748! [dst : Tight] [bytes : (Ptr (Array u8 32))]) : Tight
    (unsafe
      (unpack! dst (ptr-cast bytes : (Ptr u8)))
      (freeze! dst dst)
      dst)))

(unsafe
  (define (mask-digits! [dst : Tight] [mask : u64]) : unit
    (unsafe
      (let
        [i : i64 0]
        (while (< i 10)
          (ptr-write!
            (ptr-offset dst.words i)
            (bit-and mask (ptr-read (ptr-offset dst.words i))))
          (set! i (+ i 1)))))))

(unsafe
  (define (decode-canonical! [dst : Tight] [bytes : (Ptr (Array u8 32))]) : CanonicalAdmission
    (unsafe
      (unpack! dst (ptr-cast bytes : (Ptr u8)))
      (let
        [invalid : u64
          (bit-or
            (reduction-bit dst)
            (shr
              (cast
                (ptr-read (ptr-offset (ptr-cast bytes : (Ptr u8)) 31))
                : u64)
              (cast 7 : u64)))]
        [mask : u64 (bit-not (secret.mask-u64 invalid))]
        (mask-digits! dst mask)
        (CanonicalAdmission mask)))))

;: All ones exactly when the original bytes were canonical.
(define (canonical-mask [admission : CanonicalAdmission]) : u64
  admission.valid)

(unsafe
  (define (encode!
    [bytes : (MutPtr (Array u8 32))]
    [a : Tight]
    [work : FieldWorkspace]) : unit
    (unsafe
      (let
        [x : Tight (Tight work.base)]
        [buf : u64 (cast 0 : u64)]
        [bits : u64 (cast 0 : u64)]
        [index : i64 0]
        (freeze! x a)
        (let
          [i : i64 0]
          (while (< i 10)
            (begin
              (set!
                buf
                (bit-or buf (shl (ptr-read (ptr-offset x.words i)) bits)))
              (set! bits (+ bits (width i)))
              (while (>= bits (cast 8 : u64))
                (ptr-write!
                  (ptr-offset (ptr-cast bytes : (MutPtr u8)) index)
                  (cast buf : u8))
                (set! bits (- bits (cast 8 : u64)))
                (set! buf (shr buf (cast 8 : u64)))
                (set! index (+ index 1))))
            (set! i (+ i 1))))
        (ptr-write!
          (ptr-offset (ptr-cast bytes : (MutPtr u8)) 31)
          (cast buf : u8))))))

(unsafe
  (define (square-times!
    [dst : Tight]
    [a : Tight]
    [count : i64]
    [work : FieldWorkspace]) : unit
    (unsafe
      (square! dst a work)
      (let
        [i : i64 1]
        (while (< i count)
          (square! dst dst work)
          (set! i (+ i 1)))))))

(unsafe
  (define (pow22523! [dst : Tight] [a : Tight] [work : FieldWorkspace]) : unit
    (unsafe
      (let
        [t : Tight (Tight (ptr-offset work.base 10))]
        [s : Tight (Tight (ptr-offset work.base 20))]
        [fifty : Tight (Tight (ptr-offset work.base 30))]
        (square! t a work)
        (square-times! s t 2 work)
        (multiply! s s a work)
        (multiply! t t s work)
        (square! t t work)
        (multiply! t t s work)
        ; t = x^(2^5-1). Append blocks of 5, 10, 20, 10, 50, 100, 50 ones.
        (square-times! s t 5 work)
        (multiply! t s t work)
        (square-times! s t 10 work)
        (multiply! s s t work)
        (square-times! fifty s 20 work)
        (multiply! s fifty s work)
        (square-times! s s 10 work)
        (multiply! fifty s t work)
        (square-times! s fifty 50 work)
        (multiply! s s fifty work)
        (square-times! t s 100 work)
        (multiply! s t s work)
        (square-times! s s 50 work)
        (multiply! s s fifty work)
        (square-times! s s 2 work)
        (multiply! dst s a work)))))

(unsafe
  (define (invert-or-zero! [dst : Tight] [a : Tight] [work : FieldWorkspace]) : u64
    (unsafe
      (let
        [power : Tight (Tight (ptr-offset work.base 40))]
        [cube : Tight (Tight (ptr-offset work.base 50))]
        [mask : u64 (bit-not (zero-mask a work))]
        (pow22523! power a work)
        (square-times! power power 3 work)
        (square! cube a work)
        (multiply! cube cube a work)
        (multiply! dst power cube work)
        (mask-digits! dst mask)
        mask))))

(unsafe
  (define (sqrt-minus-one! [dst : Tight]) : unit
    (unsafe
      (ptr-write! (ptr-offset dst.words 0) (cast 34513072 : u64))
      (ptr-write! (ptr-offset dst.words 1) (cast 25610706 : u64))
      (ptr-write! (ptr-offset dst.words 2) (cast 9377949 : u64))
      (ptr-write! (ptr-offset dst.words 3) (cast 3500415 : u64))
      (ptr-write! (ptr-offset dst.words 4) (cast 12389472 : u64))
      (ptr-write! (ptr-offset dst.words 5) (cast 33281959 : u64))
      (ptr-write! (ptr-offset dst.words 6) (cast 41962654 : u64))
      (ptr-write! (ptr-offset dst.words 7) (cast 31548777 : u64))
      (ptr-write! (ptr-offset dst.words 8) (cast 326685 : u64))
      (ptr-write! (ptr-offset dst.words 9) (cast 11406482 : u64)))))

(unsafe
  (define (sqrt-ratio!
    [dst : Tight]
    [u : Tight]
    [v : Tight]
    [work : FieldWorkspace]) : u64
    (unsafe
      (let
        [x : Tight (Tight (ptr-offset work.base 40))]
        [vthree : Tight (Tight (ptr-offset work.base 50))]
        [candidate : Tight (Tight (ptr-offset work.base 60))]
        [check : Tight (Tight (ptr-offset work.base 70))]
        [neg : Tight (Tight (ptr-offset work.base 80))]
        (square! x v work)
        (multiply! vthree x v work)
        (square! x vthree work)
        (multiply! x x v work)
        (multiply! x x u work)
        (pow22523! candidate x work)
        (multiply! candidate candidate vthree work)
        (multiply! candidate candidate u work)
        (square! check candidate work)
        (multiply! check check v work)
        (negate! (Loose neg.words) u)
        (carry! neg (Loose neg.words))
        (let
          [direct : u64 (equal-mask check u work)]
          [adjust : u64 (equal-mask check neg work)]
          [valid : u64
            (bit-and (bit-or direct adjust) (bit-not (zero-mask v work)))]
          (sqrt-minus-one! x)
          (multiply! x x candidate work)
          (select! candidate adjust x candidate)
          (negate! (Loose neg.words) candidate)
          (carry! neg (Loose neg.words))
          (select! candidate (parity-mask candidate work) neg candidate)
          (zero! x)
          (select! dst valid candidate x)
          valid)))))

;: The callback receives three 32-byte codec ranges and a 130-word workspace.
;: The first 90 words are reserved by arithmetic, the next three ten-word
;: slots hold tight operands, followed by one loose output. No pointer may outlive this call.
(unsafe
  (define (with-field-storage!
    [base : (MutPtr u64)]
    [action : (-> FieldWorkspace (MutPtr u8) (MutPtr u8) (MutPtr u8) unit)]) : unit
    (unsafe
      (let
        [work : (MutPtr u64) (ptr-offset base 12)]
        ; A live owner can contain arbitrary bytes on first use. All operand
        ; handles must already meet their digit bounds on callback entry.
        (secret.wipe-words! (ptr-offset work 90) 40)
        (action
          (FieldWorkspace work)
          (ptr-cast base : (MutPtr u8))
          (ptr-cast (ptr-offset base 4) : (MutPtr u8))
          (ptr-cast (ptr-offset base 8) : (MutPtr u8)))
        (secret.wipe-words! work 130)))
    (scrub.tree!)))

;: A fixed, aligned view inside one live owner. The caller initializes the
;: input codecs and publishes the desired output range in the same owner.
(unsafe
  (define (with-secret-field!
    [owner : (&mut secret.SecretBytes)]
    [action : (-> FieldWorkspace (MutPtr u8) (MutPtr u8) (MutPtr u8) unit)]) : secret.SecretStatus
    (match (unsafe
      (secret.bytes-read-pointer owner 0 64))
      [(secret.SecretReadErr error) (secret.SecretErr error)]
      [(secret.SecretReadOk _)
        (match (unsafe
          (secret.bytes-write-pointer owner 0 1136))
          [(secret.SecretWriteErr error) (secret.SecretErr error)]
          [(secret.SecretWriteOk base)
            (unsafe
              (with-field-storage! (ptr-cast base : (MutPtr u64)) action))
            (secret.SecretOk)])])))

;: Like with-secret-field!, with four additional disjoint tight operands.
;: The callback borrows the handle array. Its codecs occupy bytes 0..95.
(unsafe
  (define (with-secret-field-quad!
    [owner : (&mut secret.SecretBytes)]
    [action
      : (->
        FieldWorkspace
        (& (Array Tight 4))
        (MutPtr u8)
        (MutPtr u8)
        (MutPtr u8)
        unit)]) : secret.SecretStatus
    (match (unsafe
      (secret.bytes-read-pointer owner 0 64))
      [(secret.SecretReadErr error) (secret.SecretErr error)]
      [(secret.SecretReadOk _)
        (match (unsafe
          (secret.bytes-write-pointer owner 0 1456))
          [(secret.SecretWriteErr error) (secret.SecretErr error)]
          [(secret.SecretWriteOk base)
            (unsafe
              (let
                [work (ptr-offset (ptr-cast base : (MutPtr u64)) 12)]
                [extra
                  (array
                    (Tight (ptr-offset work 130))
                    (Tight (ptr-offset work 140))
                    (Tight (ptr-offset work 150))
                    (Tight (ptr-offset work 160)))]
                (secret.wipe-words! (ptr-offset work 90) 80)
                (action
                  (FieldWorkspace work)
                  (& extra)
                  base
                  (ptr-offset base 32)
                  (ptr-offset base 64))
                (secret.wipe-words! work 170)))
            (scrub.tree!)
            (secret.SecretOk)])])))

;: Bytes of one live owner that `with-secret-field-wide!` reserves before
;: the caller's payload: 12 codec words, the 130-word workspace and 24
;: ten-word tight slots.
(define (secret-wide-bytes) : i64
  3056)

;: Like with-public-field-wide!, inside one live owner. Slots are zeroed on
;: entry and the workspace and slots are wiped on exit. The callback also
;: receives the `payload` bytes at offset `secret-wide-bytes`, which must be
;: initialized; the caller owns their layout and their wipe.
(unsafe
  (define (with-secret-field-wide!
    [owner : (&mut secret.SecretBytes)]
    [payload : i64]
    [action : (-> FieldWorkspace (& slots (Array Tight 24)) (MutPtr u8) unit)]) : secret.SecretStatus
    (match (unsafe
      (secret.bytes-read-pointer owner 0 (+ (secret-wide-bytes) payload)))
      [(secret.SecretReadErr error) (secret.SecretErr error)]
      [(secret.SecretReadOk _)
        (match (unsafe
          (secret.bytes-write-pointer owner 0 (+ (secret-wide-bytes) payload)))
          [(secret.SecretWriteErr error) (secret.SecretErr error)]
          [(secret.SecretWriteOk base)
            (unsafe
              (let
                [words (ptr-cast base : (MutPtr u64))]
                [extra : (Array Tight 24) (make-array Tight 24)]
                [i : i64 0]
                (while (< i 24)
                  (set!
                    (array-ref extra i)
                    (Tight (ptr-offset words (+ 142 (* 10 i)))))
                  (set! i (+ i 1)))
                ; Operand words 90..129 and every slot start at zero.
                (secret.wipe-words! (ptr-offset words 102) 280)
                (action
                  (FieldWorkspace (ptr-offset words 12))
                  (& extra)
                  (ptr-offset base (secret-wide-bytes)))
                (secret.wipe-words! (ptr-offset words 12) 370)))
            (scrub.tree!)
            (secret.SecretOk)])])))

;: Public callbacks receive the same layout in an aligned stack array.
(unsafe
  (define (with-public-field!
    [action : (-> FieldWorkspace (MutPtr u8) (MutPtr u8) (MutPtr u8) unit)]) : unit
    (let
      [storage : (Array u64 142) (make-array u64 142)]
      (unsafe
        (with-field-storage!
          (ptr-cast (ptr-addr-of storage) : (MutPtr u64))
          action)))))

;: Public callbacks with 24 more disjoint tight operands at work words
;: 130..369 and no codec ranges. The borrowed `context` is passed through
;: so the callback needs no captures. No handle may outlive this call.
(unsafe
  (define (with-public-field-wide!
    [context : (&mut bytes)]
    [action
      : (-> FieldWorkspace (& slots (Array Tight 24)) (&mut job bytes) unit)]) : unit
    (let
      [storage : (Array u64 382) (make-array u64 382)]
      [base : (MutPtr u64)
        (unsafe
          (ptr-cast (ptr-addr-of storage) : (MutPtr u64)))]
      [extra : (Array Tight 24) (make-array Tight 24)]
      [i : i64 0]
      ; Fresh zeroed storage meets every digit bound on callback entry.
      (while (< i 24)
        (set!
          (array-ref extra i)
          (unsafe
            (Tight (ptr-offset base (+ 142 (* 10 i))))))
        (set! i (+ i 1)))
      (unsafe
        (action (FieldWorkspace (ptr-offset base 12)) (& extra) context)
        (secret.wipe-words! (ptr-offset base 12) 370))
      (scrub.tree!))))

(unsafe
  (define (left [work : FieldWorkspace]) : Tight
    (unsafe
      (Tight (ptr-offset work.base 90)))))

(unsafe
  (define (right [work : FieldWorkspace]) : Tight
    (unsafe
      (Tight (ptr-offset work.base 100)))))

(unsafe
  (define (result-slot [work : FieldWorkspace]) : Tight
    (unsafe
      (Tight (ptr-offset work.base 110)))))

(unsafe
  (define (loose-result [work : FieldWorkspace]) : Loose
    (unsafe
      (Loose (ptr-offset work.base 120)))))

; The unbalanced product is still in slot zero after multiply returns.
(test
  field-product-and-carry-bounds
  (let
    [memory : (Array u64 120) (make-array u64 120)]
    [maxima : (Array i64 10)
      (array
        560698130522177803
        346777155805380762
        439100945415012565
        265712366136590454
        317503760307847327
        184647576467800146
        195906575200682089
        103582786799009838
        74309390093516851
        22517997130219530)]
    [counts : (Array i64 10) (make-array i64 10)]
    [sums : (Array i64 10) (make-array i64 10)]
    (unsafe
      (let
        [work : FieldWorkspace
          (FieldWorkspace (ptr-cast (ptr-addr-of memory) : (MutPtr u64)))]
        [a : Tight (left work)]
        [b : Tight (right work)]
        [d : Tight (result-slot work)]
        [i : i64 0]
        (while (< i 10)
          (ptr-write! (ptr-offset a.words i) (digit-mask i))
          (ptr-write! (ptr-offset b.words i) (digit-mask i))
          (set! i (+ i 1)))
        (multiply! d a b work)
        (set! i 0)
        (while (< i 10)
          (test.assert-i64-eq
            (cast (ptr-read (ptr-offset work.base i)) : i64)
            (array-ref maxima i)
            "maximum column sum")
          (test.assert-true
            (<= (ptr-read (ptr-offset d.words i)) (digit-mask i))
            "tight product")
          (set! i (+ i 1)))
        (freeze! d d)
        (test.assert-i64-eq
          (cast (ptr-read d.words) : i64)
          324
          "(2^255-1)^2 mod p")
        (set! i 0)
        (while (< i 10)
          (let
            [j : i64 0]
            (while (< j 10)
              (zero! a)
              (zero! b)
              (ptr-write! (ptr-offset a.words i) (cast 1 : u64))
              (ptr-write! (ptr-offset b.words j) (cast 1 : u64))
              (multiply! d a b work)
              (let
                [k : i64 0]
                [bit : i64 (+ (/ (+ (* 51 i) 1) 2) (/ (+ (* 51 j) 1) 2))]
                (while (< k 10)
                  (let
                    [start : i64 (/ (+ (* 51 k) 1) 2)]
                    [delta : i64 (- (% bit 255) start)]
                    (when
                      (and (>= delta 0) (< delta (cast (width k) : i64)))
                      (let
                        [factor : i64
                          (shl
                            (if (>= bit 255)
                              19
                              1)
                            delta)]
                        (set! (array-ref counts k) (+ (array-ref counts k) 1))
                        (set!
                          (array-ref sums k)
                          (+
                            (array-ref sums k)
                            (*
                              factor
                              (*
                                (cast (digit-mask i) : i64)
                                (cast (digit-mask j) : i64)))))))
                    (test.assert-i64-eq
                      (cast (ptr-read (ptr-offset d.words k)) : i64)
                      (if (and (>= delta 0) (< delta (cast (width k) : i64)))
                        (shl
                          (if (>= bit 255)
                            19
                            1)
                          delta)
                        0)
                      "basis product"))
                  (set! k (+ k 1))))
              (set! j (+ j 1))))
          (set! i (+ i 1)))
        (let
          [carry : i64 0]
          [k : i64 0]
          (while (< k 10)
            (test.assert-i64-eq (array-ref counts k) 10 "products per column")
            (test.assert-i64-eq
              (array-ref sums k)
              (array-ref maxima k)
              "independent maximum")
            (test.assert-true
              (< (+ (array-ref sums k) carry) (shl 1 60))
              "sum plus carry fits u64")
            (set!
              carry
              (shr (+ (array-ref sums k) carry) (cast (width k) : i64)))
            (set! k (+ k 1)))
          (test.assert-i64-eq carry 671088642 "last carry before folding"))
        (set! i 0)
        (while (< i 10)
          (ptr-write!
            (ptr-offset a.words i)
            (+ (* (cast 4 : u64) (digit-mask i)) (cast 3 : u64)))
          (set! i (+ i 1)))
        (carry! d (Loose a.words))
        (set! i 0)
        (while (< i 10)
          (test.assert-i64-eq
            (cast (ptr-read (ptr-offset d.words i)) : i64)
            (if (= i 0)
              75
              3)
            "carry all loose maxima")
          (set! i (+ i 1)))
        (set! i 0)
        (while (< i 10)
          (let
            [delta : i64 -1]
            (while (<= delta 1)
              (zero! a)
              (ptr-write!
                (ptr-offset a.words i)
                (cast (+ (shl 1 (cast (width i) : i64)) delta) : u64))
              (carry! d (Loose a.words))
              (let
                [j : i64 0]
                (while (< j 10)
                  (test.assert-i64-eq
                    (cast (ptr-read (ptr-offset d.words j)) : i64)
                    (cond
                      [(= i j)
                        (if (< delta 0)
                          (cast (digit-mask i) : i64)
                          delta)]
                      [(and (>= delta 0) (= j (% (+ i 1) 10)))
                        (if (= i 9)
                          19
                          1)]
                      [else 0])
                    "carry at radix boundary")
                  (set! j (+ j 1))))
              (set! delta (+ delta 1))))
          (set! i (+ i 1)))))))

(test
  field-unfrozen-comparisons
  (let
    [memory : (Array u64 130) (make-array u64 130)]
    (unsafe
      (let
        [work : FieldWorkspace
          (FieldWorkspace (ptr-cast (ptr-addr-of memory) : (MutPtr u64)))]
        [a : Tight (left work)]
        [b : Tight (right work)]
        [n : i64 0]
        (zero! b)
        (while (< n 19)
          (let
            [i : i64 0]
            (while (< i 10)
              (ptr-write! (ptr-offset a.words i) (digit-mask i))
              (set! i (+ i 1))))
          (ptr-write! a.words (- (digit-mask 0) (cast (- 18 n) : u64)))
          (ptr-write! b.words (cast n : u64))
          (test.assert-i64-eq
            (cast (equal-mask a b work) : i64)
            -1
            "p+n equals n")
          (test.assert-i64-eq
            (cast (parity-mask a work) : i64)
            (- 0 (% n 2))
            "p+n parity")
          (test.assert-i64-eq
            (cast (zero-mask a work) : i64)
            (if (= n 0)
              -1
              0)
            "p+n zero")
          (set! n (+ n 1)))))))

(test
  field-invert-zero-representatives
  (let
    [memory : (Array u64 130) (make-array u64 130)]
    (unsafe
      (let
        [work : FieldWorkspace
          (FieldWorkspace (ptr-cast (ptr-addr-of memory) : (MutPtr u64)))]
        [a : Tight (left work)]
        [loose : Loose (loose-result work)]
        [round : i64 0]
        (zero! a)
        (while (< round 2)
          (when
            (= round 1)
            (negate! loose a)
            (carry! a loose)
            (test.assert-i64-eq
              (cast (ptr-read a.words) : i64)
              67108845
              "low limb of p"))
          (test.assert-i64-eq
            (cast (invert-or-zero! a a work) : i64)
            0
            "zero inversion mask")
          (let
            [i : i64 0]
            (while (< i 10)
              (test.assert-i64-eq
                (cast (ptr-read (ptr-offset a.words i)) : i64)
                0
                "raw zero limb")
              (set! i (+ i 1))))
          (set! round (+ round 1)))))))