(import stdlib.io)

;; Direct tail calls whose arguments include stack words, written into the
;; caller's own incoming stack-argument area. Parameters past the argument
;; registers (six GP on SysV, four positions on Win64; a slice takes two) are
;; read where the caller left them unless a tail call would change their slot,
;; so each tail call below moves stack words to the slot they came from, to
;; another slot, into a register, or out of a register onto the stack. Every
;; function recurses through a counter, so none is inlined, and folds its
;; arguments with distinct weights at the end, so a word written to the wrong
;; slot, or read after its slot was overwritten, changes the printed result.
(define (slice-sum [s : (& (Slice i64))] [w : i64]) : i64
  (+ (* w (array-ref s 0)) (* (+ w 1) (array-ref s 1)) (* 7 (length s))))

;; Four slices and two scalars: on SysV `c` and `d` arrive on the stack, `x`
;; in a register and `y` on the stack. The three arms permute groups between
;; registers and stack slots, keep a group in place, and swap two stack groups.
(define (gperm
  [n : i64]
  [a : (& (Slice i64))]
  [b : (& (Slice i64))]
  [c : (& (Slice i64))]
  [d : (& (Slice i64))]
  [x : i64]
  [y : i64]) : i64
  (cond
    [(<= n 0)
      (+
        (slice-sum a 3)
        (slice-sum b 5)
        (slice-sum c 11)
        (slice-sum d 17)
        (* 23 x)
        (* 29 y))]
    [(= (% n 3) 0) (gperm (- n 1) d a c b y (+ x n))]
    [(= (% n 3) 1) (gperm (- n 1) a b d c (+ y 1) x)]
    [else (gperm (- n 1) c d a b x (- y n))]))

;; Scalars only: `n` and a..e in registers on SysV, `f` (an f64 in an XMM
;; register on SysV, on the stack on Win64) and p..s on the stack. The arms
;; forward the stack params to their own slots (identity), rotate them through
;; the stack slots, swap two of them, and trade them with register params.
(define (sperm
  [n : i64]
  [a : i64]
  [b : i64]
  [c : i64]
  [d : i64]
  [e : i64]
  [f : f64]
  [p : i64]
  [q : i64]
  [r : i64]
  [s : i64]) : i64
  (cond
    [(<= n 0)
      (+
        a
        (* 3 b)
        (* 5 c)
        (* 7 d)
        (* 11 e)
        (cast f : i64)
        (* 13 p)
        (* 17 q)
        (* 19 r)
        (* 23 s))]
    [(= (% n 5) 0) (sperm (- n 1) (+ a 1) b c d e f p q r s)]
    [(= (% n 5) 1) (sperm (- n 1) a b c d e (+ f 1.0) s p q r)]
    [(= (% n 5) 2) (sperm (- n 1) a b c d e f q p r s)]
    [(= (% n 5) 3) (sperm (- n 1) p q r s e f a b c d)]
    [else (sperm (- n 1) a b c d e f (+ p n) q s r)]))

;; A stack param that the same tail call stores over and also reads: `p` and
;; `q` go to registers while register values take their slots. If `p` or `q`
;; stayed in its slot, the read would see the value just stored there.
(define (clobber
  [n : i64]
  [a : i64]
  [b : i64]
  [c : i64]
  [d : i64]
  [e : i64]
  [p : i64]
  [q : i64]) : i64
  (if (<= n 0)
    (+ a (* 3 b) (* 5 c) (* 7 d) (* 11 e) (* 13 p) (* 17 q))
    (clobber (- n 1) p q (+ a n) d e b c)))

;; Mutual recursion between two signatures with the same stack footprint but a
;; different order, so each tail call rearranges the other's incoming area.
(define (ping
  [n : i64]
  [a : (& (Slice i64))]
  [b : (& (Slice i64))]
  [x : i64]
  [c : (& (Slice i64))]
  [y : i64]
  [d : (& (Slice i64))]) : i64
  (if (<= n 0)
    (+
      (slice-sum a 2)
      (slice-sum b 4)
      (slice-sum c 6)
      (slice-sum d 8)
      (* 10 x)
      (* 12 y))
    (pong (- n 1) y d c (+ x n) b a)))

(define (pong
  [n : i64]
  [y : i64]
  [d : (& (Slice i64))]
  [c : (& (Slice i64))]
  [x : i64]
  [b : (& (Slice i64))]
  [a : (& (Slice i64))]) : i64
  (if (<= n 0)
    (+
      (slice-sum a 3)
      (slice-sum b 5)
      (slice-sum c 7)
      (slice-sum d 9)
      (* 11 x)
      (* 13 y))
    (ping (- n 1) b a (- x y) c (+ y 1) d)))

;; Scalar mutual recursion, so the tail calls stay calls at every level. `p`
;; arrives on the stack and is always forwarded to the slot it came in, so it
;; is read where the caller left it; `q` goes to a register while a register
;; value takes its slot, and `r`/`s` trade slots. Reading `q`, `r` or `s` from
;; its incoming slot after the tail call's stores would mix up the results.
(define (sping
  [n : i64]
  [a : i64]
  [b : i64]
  [c : i64]
  [d : i64]
  [e : i64]
  [p : i64]
  [q : i64]
  [r : i64]
  [s : i64]) : i64
  (if (<= n 0)
    (+ a (* 3 b) (* 5 c) (* 7 d) (* 11 e) (* 13 p) (* 17 q) (* 19 r) (* 23 s))
    (spong (- n 1) q a b c (+ d n) p e s r)))

(define (spong
  [n : i64]
  [a : i64]
  [b : i64]
  [c : i64]
  [d : i64]
  [e : i64]
  [p : i64]
  [q : i64]
  [r : i64]
  [s : i64]) : i64
  (if (<= n 0)
    (+
      (* 2 a)
      (* 4 b)
      (* 6 c)
      (* 8 d)
      (* 10 e)
      (* 12 p)
      (* 14 q)
      (* 16 r)
      (* 18 s))
    (sping (- n 1) b q a c d p (- e n) s r)))

(define (main) : i64
  (let
    [k : i64 (io.arg-count)]
    [a0 : (Array i64 3) (array (+ k 1) 2 3)]
    [a1 : (Array i64 4) (array 10 (+ k 20) 30 40)]
    [a2 : (Array i64 2) (array 100 200)]
    [a3 : (Array i64 5) (array 1000 2000 (+ k 3000) 4000 5000)]
    [va (slice-view (& a0) 0 3)]
    [vb (slice-view (& a1) 1 3)]
    [vc (slice-view (& a2) 0 2)]
    [vd (slice-view (& a3) 2 3)]
    (io.print-format "{}\n" (gperm (+ k 40) va vb vc vd (+ k 5) (+ k 6)))
    (io.print-format "{}\n" (gperm (+ k 3) vd vc vb va k (- 0 k)))
    (io.print-format
      "{}\n"
      (sperm
        (+ k 60)
        (+ k 1)
        (+ k 2)
        (+ k 3)
        (+ k 4)
        (+ k 5)
        0.5
        (+ k 6)
        (+ k 7)
        (+ k 8)
        (+ k 9)))
    (io.print-format "{}\n" (clobber (+ k 9) 1 2 3 4 5 (+ k 6) (+ k 7)))
    (io.print-format "{}\n" (ping (+ k 25) va vb (+ k 1) vc (+ k 2) vd))
    (io.print-format "{}\n" (ping (+ k 24) vd vc k vb (+ k 3) va))
    (io.print-format
      "{}\n"
      (sping
        (+ k 31)
        (+ k 1)
        (+ k 2)
        (+ k 3)
        (+ k 4)
        (+ k 5)
        (+ k 6)
        (+ k 7)
        (+ k 8)
        (+ k 9)))
    42))