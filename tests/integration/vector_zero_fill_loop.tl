;; A counted loop pushing zero into a fresh `with-capacity` vector, which the
;; optimizer turns into `zeroed`, builds the same length, capacity and contents
;; as the loop at every opt level, for n > 0, n = 0 and n < 0. Look-alikes that
;; must keep their loop (a user module's own `with-capacity`/`push-ref!`, a
;; nonzero element, a body with another effect, a parameter bound or element
;; reassigned before, inside or after the loop) keep their observable effects.
(import stdlib.vector)
(import (vector.vector i64) as iv)
(import (vector.vector f32 core) as fv)
(import (vector.vector u8 core) as bv)
(import vector_zero_fill_mine as mine)

(define (zero-loop [n : i64]) : iv.Vec
  (let
    [v : iv.Vec (iv.with-capacity n)]
    [i : i64 0]
    (while (< i n)
      (iv.push-ref! (&mut v) 0)
      (set! i (+ i 1)))
    v))

;; The reference: push a 1, then overwrite it with 0.
(define (overwrite-loop [n : i64]) : iv.Vec
  (let
    [v : iv.Vec (iv.with-capacity n)]
    [i : i64 0]
    (while (< i n)
      (iv.push-ref! (&mut v) 1)
      (iv.set-ref! (&mut v) i 0)
      (set! i (+ i 1)))
    v))

(define (same? [a : (& iv.Vec)] [b : (& iv.Vec)]) : bool
  (let
    [ok : bool
      (and (= (iv.len a) (iv.len b)) (= (iv.capacity a) (iv.capacity b)))]
    [i : i64 0]
    (while (< i (iv.len a))
      (set! ok (and ok (= (iv.get a i 7) (iv.get b i 9))))
      (set! i (+ i 1)))
    ok))

(define (plane [n : i64]) : fv.Vec
  (let
    [v : fv.Vec (fv.with-capacity n)]
    [z : f32 (ann 0.0 : f32)]
    [i : i64 0]
    (while (< i n)
      (fv.push! v z)
      (set! i (+ i 1)))
    v))

;; The counter stays observable after the loop.
(define (bytes-counter [n : i64]) : i64
  (let
    [v : bv.Vec (bv.with-capacity n)]
    [i : i64 0]
    (while (< i n)
      (bv.push-ref! (&mut v) 0)
      (set! i (+ i 1)))
    (+ (* 100 i) (bv.len (& v)))))

(define (nonzero [n : i64]) : i64
  (let
    [v : iv.Vec (iv.with-capacity n)]
    [i : i64 0]
    (while (< i n)
      (iv.push-ref! (&mut v) 3)
      (set! i (+ i 1)))
    (iv.get (& v) (- n 1) 0)))

(define (user-module [n : i64]) : i64
  (let
    [v : mine.Vec (mine.with-capacity n)]
    [i : i64 0]
    (while (< i n)
      (mine.push-ref! (&mut v) 0)
      (set! i (+ i 1)))
    (+ v.len mine.pushes)))

(define (bound-set-before [n : i64]) : i64
  (let
    [v : iv.Vec (iv.with-capacity n)]
    [i : i64 0]
    (set! n 3)
    (while (< i n)
      (iv.push-ref! (&mut v) 0)
      (set! i (+ i 1)))
    (iv.len (& v))))

(define (bound-set-inside [n : i64]) : i64
  (let
    [v : iv.Vec (iv.with-capacity n)]
    [i : i64 0]
    (while (< i n)
      (iv.push-ref! (&mut v) 0)
      (set! n 3)
      (set! i (+ i 1)))
    (iv.len (& v))))

(define (element-set-after [z : i64] [n : i64]) : i64
  (let
    [v : iv.Vec (iv.with-capacity n)]
    [i : i64 0]
    (while (< i n)
      (iv.push-ref! (&mut v) z)
      (set! i (+ i 1)))
    (set! z 0)
    (+ z (iv.get (& v) (- n 1) 9))))

(define (main) : i64
  (let
    [score : i64 0]
    (for [n (array (ann 5 : i64) 1 0 -3 37)]
      (when
        (same? (& (zero-loop n)) (& (overwrite-loop n)))
        (set! score (+ score 1))))
    (let
      [p : fv.Vec (plane 6)]
      (when
        (and
          (= (fv.len (& p)) 6)
          (= (fv.capacity (& p)) 6)
          (= (fv.get (& p) 5 1.0) 0.0))
        (set! score (+ score 10))))
    (when (= (bytes-counter 4) 404) (set! score (+ score 100)))
    (when (= (bytes-counter -2) 0) (set! score (+ score 1000)))
    (when (= (nonzero 3) 3) (set! score (+ score 10000)))
    (when (= (user-module 4) 8) (set! score (+ score 100000)))
    ;; `zeroed` of a negative count is empty with capacity 1; a positive count
    ;; gives that many zeros, for core vectors too.
    (when
      (and
        (= (iv.len (& (iv.zeroed -3))) 0)
        (= (iv.capacity (& (iv.zeroed -3))) 1)
        (= (bv.len (& (bv.zeroed 42))) 42)
        (= (bv.get (& (bv.zeroed 42)) 41 9) 0)
        (= (bv.len (& (bv.zeroed -1))) 0))
      (set! score (+ score 1000000)))
    (when (= (bound-set-before 10) 3) (set! score (+ score 10000000)))
    (when (= (bound-set-inside 10) 3) (set! score (+ score 100000000)))
    (when (= (element-set-after 7 4) 7) (set! score (+ score 1000000000)))
    (if (= score 1111111115)
      42
      (bit-and score 255))))