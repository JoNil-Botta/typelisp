;; c114: scalar f32/f64 selects. At -O2 the second `(if (cmp a b) x y)` of a
;; chain (its branch block opens with the first one's join phi) becomes a
;; branchless select: `minss`/`maxss` (`sd` for f64) only on the two bit-exact
;; rows (`a < b ? a : b`, `a < b ? b : a` and their `>` mirrors), a compare-mask
;; blend for every other compare and arm order, and a flag blend for an integer
;; compare. Feeding `(f (f a b) c)` over every triple gives that select every
;; operand pair (`a = b = p`, `c = q`): signed zeros, equal operands, infinities,
;; subnormals and NaNs with distinct signs and payloads. The printed bit hashes
;; are identical at every opt level. See
;; tests/codegen/asm-shape.d/c114-f32-select.cases.
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.math)

(define (lt-ab-f32 [a : f32] [b : f32]) : f32
  (if (< a b)
    a
    b))

(define (lt-ab-chain-f32 [p : f32] [q : f32] [r : f32]) : f32
  (lt-ab-f32 (lt-ab-f32 p q) r))

(define (lt-ba-f32 [a : f32] [b : f32]) : f32
  (if (< a b)
    b
    a))

(define (lt-ba-chain-f32 [p : f32] [q : f32] [r : f32]) : f32
  (lt-ba-f32 (lt-ba-f32 p q) r))

(define (gt-ab-f32 [a : f32] [b : f32]) : f32
  (if (> a b)
    a
    b))

(define (gt-ab-chain-f32 [p : f32] [q : f32] [r : f32]) : f32
  (gt-ab-f32 (gt-ab-f32 p q) r))

(define (gt-ba-f32 [a : f32] [b : f32]) : f32
  (if (> a b)
    b
    a))

(define (gt-ba-chain-f32 [p : f32] [q : f32] [r : f32]) : f32
  (gt-ba-f32 (gt-ba-f32 p q) r))

(define (le-ab-f32 [a : f32] [b : f32]) : f32
  (if (<= a b)
    a
    b))

(define (le-ab-chain-f32 [p : f32] [q : f32] [r : f32]) : f32
  (le-ab-f32 (le-ab-f32 p q) r))

(define (le-ba-f32 [a : f32] [b : f32]) : f32
  (if (<= a b)
    b
    a))

(define (le-ba-chain-f32 [p : f32] [q : f32] [r : f32]) : f32
  (le-ba-f32 (le-ba-f32 p q) r))

(define (ge-ab-f32 [a : f32] [b : f32]) : f32
  (if (>= a b)
    a
    b))

(define (ge-ab-chain-f32 [p : f32] [q : f32] [r : f32]) : f32
  (ge-ab-f32 (ge-ab-f32 p q) r))

(define (ge-ba-f32 [a : f32] [b : f32]) : f32
  (if (>= a b)
    b
    a))

(define (ge-ba-chain-f32 [p : f32] [q : f32] [r : f32]) : f32
  (ge-ba-f32 (ge-ba-f32 p q) r))

(define (eq-ab-f32 [a : f32] [b : f32]) : f32
  (if (= a b)
    a
    b))

(define (eq-ab-chain-f32 [p : f32] [q : f32] [r : f32]) : f32
  (eq-ab-f32 (eq-ab-f32 p q) r))

(define (ne-ab-f32 [a : f32] [b : f32]) : f32
  (if (!= a b)
    a
    b))

(define (ne-ab-chain-f32 [p : f32] [q : f32] [r : f32]) : f32
  (ne-ab-f32 (ne-ab-f32 p q) r))

(define (other-f32 [a : f32] [b : f32] [c : f32]) : f32
  (if (< a b)
    c
    a))

(define (other-chain-f32 [p : f32] [q : f32] [r : f32]) : f32
  (other-f32 (other-f32 p q r) r q))

(define (int-f32 [i : i64] [j : i64] [a : f32] [b : f32]) : f32
  (if (< i j)
    a
    b))

;; An integer compare reading the first select's bits picks the second.
(define (int-chain-f32 [i : i64] [j : i64] [p : f32] [q : f32] [r : f32]) : f32
  (let
    [m : f32 (int-f32 i j p q)]
    (if (< (math.f32-to-bits m) (math.f32-to-bits r))
      m
      r)))

(define (lt-ab-f64 [a : f64] [b : f64]) : f64
  (if (< a b)
    a
    b))

(define (lt-ab-chain-f64 [p : f64] [q : f64] [r : f64]) : f64
  (lt-ab-f64 (lt-ab-f64 p q) r))

(define (lt-ba-f64 [a : f64] [b : f64]) : f64
  (if (< a b)
    b
    a))

(define (lt-ba-chain-f64 [p : f64] [q : f64] [r : f64]) : f64
  (lt-ba-f64 (lt-ba-f64 p q) r))

(define (gt-ab-f64 [a : f64] [b : f64]) : f64
  (if (> a b)
    a
    b))

(define (gt-ab-chain-f64 [p : f64] [q : f64] [r : f64]) : f64
  (gt-ab-f64 (gt-ab-f64 p q) r))

(define (gt-ba-f64 [a : f64] [b : f64]) : f64
  (if (> a b)
    b
    a))

(define (gt-ba-chain-f64 [p : f64] [q : f64] [r : f64]) : f64
  (gt-ba-f64 (gt-ba-f64 p q) r))

(define (le-ab-f64 [a : f64] [b : f64]) : f64
  (if (<= a b)
    a
    b))

(define (le-ab-chain-f64 [p : f64] [q : f64] [r : f64]) : f64
  (le-ab-f64 (le-ab-f64 p q) r))

(define (le-ba-f64 [a : f64] [b : f64]) : f64
  (if (<= a b)
    b
    a))

(define (le-ba-chain-f64 [p : f64] [q : f64] [r : f64]) : f64
  (le-ba-f64 (le-ba-f64 p q) r))

(define (ge-ab-f64 [a : f64] [b : f64]) : f64
  (if (>= a b)
    a
    b))

(define (ge-ab-chain-f64 [p : f64] [q : f64] [r : f64]) : f64
  (ge-ab-f64 (ge-ab-f64 p q) r))

(define (ge-ba-f64 [a : f64] [b : f64]) : f64
  (if (>= a b)
    b
    a))

(define (ge-ba-chain-f64 [p : f64] [q : f64] [r : f64]) : f64
  (ge-ba-f64 (ge-ba-f64 p q) r))

(define (eq-ab-f64 [a : f64] [b : f64]) : f64
  (if (= a b)
    a
    b))

(define (eq-ab-chain-f64 [p : f64] [q : f64] [r : f64]) : f64
  (eq-ab-f64 (eq-ab-f64 p q) r))

(define (ne-ab-f64 [a : f64] [b : f64]) : f64
  (if (!= a b)
    a
    b))

(define (ne-ab-chain-f64 [p : f64] [q : f64] [r : f64]) : f64
  (ne-ab-f64 (ne-ab-f64 p q) r))

(define (other-f64 [a : f64] [b : f64] [c : f64]) : f64
  (if (< a b)
    c
    a))

(define (other-chain-f64 [p : f64] [q : f64] [r : f64]) : f64
  (other-f64 (other-f64 p q r) r q))

(define (int-f64 [i : i64] [j : i64] [a : f64] [b : f64]) : f64
  (if (< i j)
    a
    b))

;; An integer compare reading the first select's bits picks the second.
(define (int-chain-f64 [i : i64] [j : i64] [p : f64] [q : f64] [r : f64]) : f64
  (let
    [m : f64 (int-f64 i j p q)]
    (if (< (math.f64-to-bits m) (math.f64-to-bits r))
      m
      r)))

;; Self-recursion keeps the trip count opaque, so no loop below is unrolled and
;; folded away.
(define (opaque-count [n : i64] [k : i64]) : i64
  (if (> k 0)
    (opaque-count n (- k 1))
    n))

(define (mix [h : u64] [bits : u64]) : u64
  (bit-xor (bit-or (shl h 7) (shr h 57)) bits))

(define (mix32 [h : u64] [value : f32]) : u64
  (mix h (cast (math.f32-to-bits value) : u64)))

(define (mix64 [h : u64] [value : f64]) : u64
  (mix h (math.f64-to-bits value)))

(define (main) : i64
  (let
    ;; Signed zeros, an equal pair, subnormals, infinities, quiet/signaling
    ;; NaNs with distinct signs and payloads.
    [wide : (Array u64 12)
      (array
        (cast 0x0000000000000000 : u64)
        0x8000000000000000
        0x3ff0000000000000
        0x3ff0000000000000
        0xbff0000000000000
        0x0000000000000001
        0x7ff0000000000000
        0xfff0000000000000
        0x7ff8000000000001
        0xfff8000000000042
        0x7ff0000000000001
        0x4000000000000000)]
    [narrow : (Array u32 12)
      (array
        (cast 0x00000000 : u32)
        0x80000000
        0x3f800000
        0x3f800000
        0xbf800000
        0x00000001
        0x7f800000
        0xff800000
        0x7fc00001
        0xffc00042
        0x7f800001
        0x40000000)]
    [n : i64 (opaque-count 12 3)]
    [hash : (Array u64 24) (make-array u64 24)]
    (for [i (iterator.range 0 n)]
      (for [j (iterator.range 0 n)]
        (for [k (iterator.range 0 n)]
          (let
            [a : f32 (math.f32-from-bits (array-ref narrow i))]
            [b : f32 (math.f32-from-bits (array-ref narrow j))]
            [c : f32 (math.f32-from-bits (array-ref narrow k))]
            [x : f64 (math.f64-from-bits (array-ref wide i))]
            [y : f64 (math.f64-from-bits (array-ref wide j))]
            [z : f64 (math.f64-from-bits (array-ref wide k))]
            (set!
              (array-ref hash 0)
              (mix32 (array-ref hash 0) (lt-ab-chain-f32 a b c)))
            (set!
              (array-ref hash 1)
              (mix32 (array-ref hash 1) (lt-ba-chain-f32 a b c)))
            (set!
              (array-ref hash 2)
              (mix32 (array-ref hash 2) (gt-ab-chain-f32 a b c)))
            (set!
              (array-ref hash 3)
              (mix32 (array-ref hash 3) (gt-ba-chain-f32 a b c)))
            (set!
              (array-ref hash 4)
              (mix32 (array-ref hash 4) (le-ab-chain-f32 a b c)))
            (set!
              (array-ref hash 5)
              (mix32 (array-ref hash 5) (le-ba-chain-f32 a b c)))
            (set!
              (array-ref hash 6)
              (mix32 (array-ref hash 6) (ge-ab-chain-f32 a b c)))
            (set!
              (array-ref hash 7)
              (mix32 (array-ref hash 7) (ge-ba-chain-f32 a b c)))
            (set!
              (array-ref hash 8)
              (mix32 (array-ref hash 8) (eq-ab-chain-f32 a b c)))
            (set!
              (array-ref hash 9)
              (mix32 (array-ref hash 9) (ne-ab-chain-f32 a b c)))
            (set!
              (array-ref hash 10)
              (mix32 (array-ref hash 10) (other-chain-f32 a b c)))
            (set!
              (array-ref hash 11)
              (mix32 (array-ref hash 11) (int-chain-f32 i j a b c)))
            (set!
              (array-ref hash 12)
              (mix64 (array-ref hash 12) (lt-ab-chain-f64 x y z)))
            (set!
              (array-ref hash 13)
              (mix64 (array-ref hash 13) (lt-ba-chain-f64 x y z)))
            (set!
              (array-ref hash 14)
              (mix64 (array-ref hash 14) (gt-ab-chain-f64 x y z)))
            (set!
              (array-ref hash 15)
              (mix64 (array-ref hash 15) (gt-ba-chain-f64 x y z)))
            (set!
              (array-ref hash 16)
              (mix64 (array-ref hash 16) (le-ab-chain-f64 x y z)))
            (set!
              (array-ref hash 17)
              (mix64 (array-ref hash 17) (le-ba-chain-f64 x y z)))
            (set!
              (array-ref hash 18)
              (mix64 (array-ref hash 18) (ge-ab-chain-f64 x y z)))
            (set!
              (array-ref hash 19)
              (mix64 (array-ref hash 19) (ge-ba-chain-f64 x y z)))
            (set!
              (array-ref hash 20)
              (mix64 (array-ref hash 20) (eq-ab-chain-f64 x y z)))
            (set!
              (array-ref hash 21)
              (mix64 (array-ref hash 21) (ne-ab-chain-f64 x y z)))
            (set!
              (array-ref hash 22)
              (mix64 (array-ref hash 22) (other-chain-f64 x y z)))
            (set!
              (array-ref hash 23)
              (mix64 (array-ref hash 23) (int-chain-f64 i j x y z)))))))
    (for [k (iterator.range 0 24)]
      (io.println "{}" (array-ref hash k)))
    42))