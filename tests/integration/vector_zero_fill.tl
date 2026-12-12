;; ZERO-FILL (src/compiler_lower.tl): a counted loop that only pushes zero into
;; a fresh `with-capacity` vector sets the vector's length and the counter
;; instead. Each rewritten loop must match the loop it replaces, and each
;; near-miss must keep its loop. `main` counts the passing checks.
(import stdlib.arena)
(import stdlib.io)
(import stdlib.vector)
(import (vector.vector i64) as iv)
(import (vector.vector i64))
(import (vector.vector f32 core) as fv)
(import (vector.vector f64 core) as dv)
(import (vector.vector u8 core) as bv)

;; 100000 * counter + 1000 * capacity + 10 * length + nonzero elements.
(define (shape [v : (& iv.Vec)] [counter : i64]) : i64
  (let
    [dirty : i64 0]
    [at : i64 0]
    (while (< at (iv.len v))
      (when (!= (iv.get v at 1) 0) (set! dirty (+ dirty 1)))
      (set! at (+ at 1)))
    (+ (* 100000 counter) (* 1000 (iv.capacity v)) (* 10 (iv.len v)) dirty)))

(define (zeros [n : i64]) : iv.Vec
  (let
    [v : iv.Vec (iv.with-capacity n)]
    [i : i64 0]
    (while (< i n)
      (iv.push! v 0)
      (set! i (+ i 1)))
    v))

(define (zeros-shape [n : i64]) : i64
  (let
    [v : iv.Vec (iv.with-capacity n)]
    [i : i64 0]
    (while (< i n)
      (iv.push-ref! (&mut v) 0)
      (set! i (+ i 1)))
    (shape (& v) i)))

;; The let is a plain value here, and the vector still grows afterwards.
(define (zeros-then-grow [n : i64]) : i64
  (+
    0
    (let
      [v : iv.Vec (iv.with-capacity n)]
      [i : i64 0]
      (while (< i n)
        (iv.push! v 0)
        (set! i (+ i 1)))
      (iv.push! v 7)
      (shape (& v) i))))

(define (floats [n : i64]) : i64
  (let
    [v : fv.Vec (fv.with-capacity n)]
    [z : f32 (ann 0.0 : f32)]
    [i : i64 0]
    (while (< i n)
      (fv.push! v z)
      (set! i (+ i 1)))
    (if (= (fv.get (& v) (- n 1) (ann 1.0 : f32)) (ann 0.0 : f32))
      (fv.len (& v))
      -1)))

;; A negative zero is not zero bits.
(define (negative-zeros [n : i64]) : bool
  (let
    [v : dv.Vec (dv.with-capacity n)]
    [i : i64 0]
    (while (< i n)
      (dv.push! v -0.0)
      (set! i (+ i 1)))
    (< (/ 1.0 (dv.get (& v) 0 1.0)) 0.0)))

;; The pushed element is the counter, which is only zero at first.
(define (iota [n : i64]) : i64
  (let
    [v : iv.Vec (iv.with-capacity n)]
    [i : i64 0]
    (while (< i n)
      (iv.push! v i)
      (set! i (+ i 1)))
    (shape (& v) i)))

(define (bound-by-reference [n : (& i64)]) : i64
  (let
    [v : iv.Vec (iv.with-capacity (deref n))]
    [i : i64 0]
    (while (< i (deref n))
      (iv.push! v 0)
      (set! i (+ i 1)))
    (shape (& v) i)))

(define (bound-set-before [n : i64]) : i64
  (let
    [v : iv.Vec (iv.with-capacity n)]
    [i : i64 0]
    (set! n 3)
    (while (< i n)
      (iv.push! v 0)
      (set! i (+ i 1)))
    (shape (& v) i)))

(define (bound-set-inside [n : i64]) : i64
  (let
    [v : iv.Vec (iv.with-capacity n)]
    [i : i64 0]
    (while (< i n)
      (iv.push! v 0)
      (set! n 3)
      (set! i (+ i 1)))
    (shape (& v) i)))

;; `with-capacity` reads the outer `n`, the loop the inner one.
(define (bound-rebound [n : i64]) : i64
  (let
    [v : iv.Vec (iv.with-capacity n)]
    [n : i64 2]
    [i : i64 0]
    (while (< i n)
      (iv.push! v 0)
      (set! i (+ i 1)))
    (shape (& v) i)))

;; The bound and the counter are one name.
(define (bound-is-counter [n : i64]) : i64
  (let
    [v : iv.Vec (iv.with-capacity n)]
    [n : i64 0]
    (while (< n n)
      (iv.push! v 0)
      (set! n (+ n 1)))
    (shape (& v) n)))

;; The loop fills the second `v`, whose capacity is 1.
(define (vector-rebound [n : i64]) : i64
  (let
    ;; lint-allow: unused-variable
    [v : iv.Vec (iv.with-capacity n)]
    [v : iv.Vec (iv.with-capacity 1)]
    [i : i64 0]
    (while (< i n)
      (iv.push! v 0)
      (set! i (+ i 1)))
    (shape (& v) i)))

(define (counter-rebound [n : i64]) : i64
  (let
    [v : iv.Vec (iv.with-capacity n)]
    ;; lint-allow: unused-variable
    [i : i64 0]
    [i : i64 2]
    (while (< i n)
      (iv.push! v 0)
      (set! i (+ i 1)))
    (shape (& v) i)))

(define (element-rebound [n : i64]) : i64
  (let
    [v : iv.Vec (iv.with-capacity n)]
    ;; lint-allow: unused-variable
    [z : i64 0]
    [z : i64 5]
    [i : i64 0]
    (while (< i n)
      (iv.push! v z)
      (set! i (+ i 1)))
    (shape (& v) i)))

;; `v.len` names the outer vector's length, then the fresh vector's.
(define (bound-is-own-length) : i64
  (let
    [v : iv.Vec (zeros 5)]
    (let
      [v : iv.Vec (iv.with-capacity v.len)]
      [i : i64 0]
      (while (< i v.len)
        (iv.push! v 0)
        (set! i (+ i 1)))
      (shape (& v) i))))

;; Imported flat, the two callees can be hidden by locals.
(define (flat-names [n : i64]) : i64
  (let
    [v : iv.Vec (with-capacity n)]
    [i : i64 0]
    (while (< i n)
      (push-ref! (&mut v) 0)
      (set! i (+ i 1)))
    (shape (& v) i)))

(define (push-two [v : (&mut iv.Vec)] [value : i64]) : unit
  (iv.push-ref! v (+ value 1))
  (iv.push-ref! v value))

(define (half-capacity [n : i64]) : iv.Vec
  (iv.with-capacity (/ n 2)))

(define (shadowed-push [push-ref! : (-> (&mut iv.Vec) i64 unit)] [n : i64]) : i64
  (let
    [v : iv.Vec (iv.with-capacity n)]
    [i : i64 0]
    (while (< i n)
      (push-ref! (&mut v) 0)
      (set! i (+ i 1)))
    (shape (& v) i)))

(define (shadowed-build [with-capacity : (-> i64 iv.Vec)] [n : i64]) : i64
  (let
    [v : iv.Vec (with-capacity n)]
    [i : i64 0]
    (while (< i n)
      (iv.push! v 0)
      (set! i (+ i 1)))
    (shape (& v) i)))

;; The pushes go to the caller's vector, so the fresh one stays empty.
(define (push-elsewhere [other : (&mut iv.Vec)] [n : i64]) : i64
  (let
    [v : iv.Vec (iv.with-capacity n)]
    [i : i64 0]
    (while (< i n)
      (iv.push-ref! other 0)
      (set! i (+ i 1)))
    (shape (& v) i)))

(define (pushed-elsewhere [n : i64]) : i64
  (let
    [other : iv.Vec (iv.with-capacity n)]
    [fresh : i64 (push-elsewhere (&mut other) n)]
    (+ fresh (iv.len (& other)))))

;; One loop expression expanded twice: only the first starts from a fresh
;; vector.
(defmacro (twice [loop : Expr] [between : Expr]) : unit
  `(begin
    ,loop
    ,between
    ,loop))

(define (repeated-loop [n : i64]) : i64
  (let
    [v : iv.Vec (iv.with-capacity n)]
    [i : i64 0]
    (twice
      (while (< i n)
        (iv.push! v 0)
        (set! i (+ i 1)))
      (set! i 0))
    (shape (& v) i)))

;; Fills `n` words, or `n` bytes, of the active arena with ones, so a later
;; allocation after a rewind starts on dirty storage.
(define (dirty [n : i64]) : i64
  (let
    [v : iv.Vec (iv.with-capacity n)]
    [i : i64 0]
    (while (< i n)
      (iv.push! v -1)
      (set! i (+ i 1)))
    (- (iv.len (& v)) n)))

(define (zero-bytes [n : i64]) : i64
  (let
    [v : bv.Vec (bv.with-capacity n)]
    [i : i64 0]
    (while (< i n)
      (bv.push! v 0)
      (set! i (+ i 1)))
    (let
      [bad : i64 (- (bv.len (& v)) n)]
      [at : i64 0]
      (while (< at n)
        (when (!= (bv.get (& v) at 1) 0) (set! bad (+ bad 1)))
        (set! at (+ at 1)))
      bad)))

;; The wrong elements of rewritten fills on rewound storage, for lengths on
;; both sides of the runtime's small and bulk zeroing paths.
(define (reused-storage) : i64
  (let
    [owner : arena.Arena (arena.make)]
    [bad : i64 0]
    (for [n (array (ann 1 : i64) 2 3 7 8 9 15 16 17 31 100 700)]
      (let
        [phase : arena.ArenaPhase (arena.phase owner)]
        (set! bad (+ bad (in-arena owner (dirty (+ n 8)))))
        (arena.rewind-safe! phase))
      (let
        [phase : arena.ArenaPhase (arena.phase owner)]
        (set! bad (+ bad (in-arena owner (- (zeros-shape n) (* n 101010)))))
        (arena.rewind-safe! phase))
      (let
        [phase : arena.ArenaPhase (arena.phase owner)]
        (set! bad (+ bad (in-arena owner (dirty (+ n 8)))))
        (arena.rewind-safe! phase))
      (let
        [phase : arena.ArenaPhase (arena.phase owner)]
        (set! bad (+ bad (in-arena owner (zero-bytes n))))
        (arena.rewind-safe! phase)))
    (arena.destroy-safe! owner)
    bad))

(define failures : i64
  0)

(define (check [label : String] [got : i64] [want : i64]) : unit
  (when
    (!= got want)
    (set! failures (+ failures 1))
    (io.println "{}: {} != {}" label got want)))

(define (main) : i64
  (check "zeros" (shape (& (zeros 5)) 0) 5050)
  (check "zeros 5" (zeros-shape 5) 505050)
  (check "zeros 0" (zeros-shape 0) 1000)
  (check "zeros -3" (zeros-shape -3) 1000)
  (check "grow" (zeros-then-grow 4) 408051)
  (check "floats" (floats 6) 6)
  (check
    "negative zeros"
    (if (negative-zeros 3)
      1
      0)
    1)
  (check "iota" (iota 4) 404043)
  (check "by reference" (bound-by-reference (& 6)) 606060)
  (check "bound set before" (bound-set-before 10) 310030)
  (check "bound set inside" (bound-set-inside 10) 310030)
  (check "bound rebound" (bound-rebound 6) 206020)
  (check "bound is counter" (bound-is-counter 6) 6000)
  (check "vector rebound" (vector-rebound 5) 508050)
  (check "counter rebound" (counter-rebound 6) 606040)
  (check "element rebound" (element-rebound 3) 303033)
  (check "own length" (bound-is-own-length) 5000)
  (check "flat names" (flat-names 5) 505050)
  (check "shadowed push" (shadowed-push push-two 4) 408084)
  (check "shadowed build" (shadowed-build half-capacity 8) 808080)
  (check "pushed elsewhere" (pushed-elsewhere 4) 404004)
  (check "repeated loop" (repeated-loop 5) 510100)
  (check "reused storage" (reused-storage) 0)
  (if (= failures 0)
    42
    failures))