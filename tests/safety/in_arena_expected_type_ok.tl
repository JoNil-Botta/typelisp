;; #11143: `in-arena`, `with-arena`, and `with` propagate expected types into
;; their bodies during lowering as well as typechecking.
(import stdlib.arena)

(extern (tl_arena_poison_enable) : unit)

(defenum E1
  (Empty)
  (Tag i64))

(defenum E2
  (Empty)
  (Tag i64))

(defstruct Pair
  (a u8)
  (b i64))

(define (cleanup-id [_x : i64]) : unit
  unit)

(define (take-box [b : (Box i64)]) : bool
  (= (deref b) -1))

(define (take-e2 [e : E2]) : bool
  (match e
    [(E2.Tag v) (= v -1)]
    [(E2.Empty) true]))

(define (take-u8 [v : u8]) : bool
  (= v 200))

(define (take-f32 [v : f32]) : bool
  (= v 1.5))

(define (take-tuple [t : (Tuple u8 i64)]) : bool
  (and (= (tuple-ref t 0) 7) (= (tuple-ref t 1) -1)))

(define (take-pair [p : Pair]) : bool
  (and (= p.a 7) (= p.b -1)))

(define (take-arr [a : (Array u8 2)]) : bool
  (and (= (array-ref a 0) 1) (= (array-ref a 1) 200)))

(define (ret-in-arena-u8 [s : arena.Arena]) : u8
  (in-arena s 200))

(define (ret-in-arena-f32 [s : arena.Arena]) : f32
  (in-arena s 1.5))

(define (ret-in-arena-arr [s : arena.Arena]) : (Array u8 2)
  (in-arena s (array 1 200)))

(define (ret-with-arena-e2) : E2
  (with-arena r (Tag -1)))

(define (ret-with-arena-empty) : E2
  (with-arena r Empty))

(define (ret-with-arena-u8) : u8
  (with-arena r 200))

(define (ret-with-arena-f32) : f32
  (with-arena r 1.5))

(define (ret-with-arena-tuple) : (Tuple u8 i64)
  (with-arena r (tuple 7 -1)))

(define (ret-with-arena-pair) : Pair
  (with-arena r (Pair 7 -1)))

(define (ret-with-arena-arr) : (Array u8 2)
  (with-arena r (array 1 200)))

(define (ret-with-res-box) : (Box i64)
  (with ([x 0 cleanup-id]) (box -1)))

(define (ret-with-res-e2) : E2
  (with ([x 0 cleanup-id]) (Tag -1)))

(define (ret-with-res-empty) : E2
  (with ([x 0 cleanup-id]) Empty))

(define (ret-with-res-u8) : u8
  (with ([x 0 cleanup-id]) 200))

(define (ret-with-res-f32) : f32
  (with ([x 0 cleanup-id]) 1.5))

(define (ret-with-res-tuple) : (Tuple u8 i64)
  (with ([x 0 cleanup-id]) (tuple 7 -1)))

(define (ret-with-res-pair) : Pair
  (with ([x 0 cleanup-id]) (Pair 7 -1)))

(define (ret-with-res-arr) : (Array u8 2)
  (with ([x 0 cleanup-id]) (array 1 200)))

(define (check-in-arena-box) : bool
  (let
    [s (arena.make)]
    [t : (Box i64) (in-arena s (box -1))]
    [first-ok : bool (= (deref t) -1)]
    (set! t (in-arena s (box -1)))
    (and first-ok (= (deref t) -1))))

(define (check-in-arena-forms) : i64
  (let
    [s (arena.make)]
    [e1 : E2 (in-arena s (Tag -1))]
    [e1b : E2 (in-arena s Empty)]
    [u1 : u8 (in-arena s 200)]
    [f1 : f32 (in-arena s 1.5)]
    [t1 : (Tuple u8 i64) (in-arena s (tuple 7 -1))]
    [p1 : Pair (in-arena s (Pair 7 -1))]
    [a1 : (Array u8 2) (in-arena s (array 1 200))]
    (set! u1 (in-arena s 200))
    (set! f1 (in-arena s 1.5))
    (unless
      (match e1
        [(E2.Tag v) (= v -1)]
        [(E2.Empty) false])
      (return 1))
    (unless
      (match e1b
        [(E2.Empty) true]
        [(E2.Tag _) false])
      (return 2))
    (unless (= u1 200) (return 3))
    (unless (= f1 1.5) (return 4))
    (unless (and (= (tuple-ref t1 0) 7) (= (tuple-ref t1 1) -1)) (return 5))
    (unless (and (= p1.a 7) (= p1.b -1)) (return 6))
    (unless (and (= (array-ref a1 0) 1) (= (array-ref a1 1) 200)) (return 7))
    (unless (take-u8 (in-arena s 200)) (return 8))
    (unless (take-f32 (in-arena s 1.5)) (return 9))
    (unless (take-arr (in-arena s (array 1 200))) (return 10))
    0))

(define (check-with-arena-forms) : i64
  (let
    [e2 : E2 (with-arena r (Tag -1))]
    [e2b : E2 (with-arena r Empty)]
    [u2 : u8 (with-arena r 200)]
    [f2 : f32 (with-arena r 1.5)]
    [t2 : (Tuple u8 i64) (with-arena r (tuple 7 -1))]
    [p2 : Pair (with-arena r (Pair 7 -1))]
    [a2 : (Array u8 2) (with-arena r (array 1 200))]
    (set! e2 (with-arena r (Tag -1)))
    (set! u2 (with-arena r 200))
    (set! f2 (with-arena r 1.5))
    (set! t2 (with-arena r (tuple 7 -1)))
    (set! p2 (with-arena r (Pair 7 -1)))
    (set! a2 (with-arena r (array 1 200)))
    (unless (take-e2 e2) (return 11))
    (unless (take-e2 e2b) (return 12))
    (unless (take-u8 u2) (return 13))
    (unless (take-f32 f2) (return 14))
    (unless (take-tuple t2) (return 15))
    (unless (take-pair p2) (return 16))
    (unless (take-arr a2) (return 17))
    (unless (take-e2 (with-arena r (Tag -1))) (return 18))
    (unless (take-e2 (with-arena r Empty)) (return 19))
    (unless (take-u8 (with-arena r 200)) (return 20))
    (unless (take-f32 (with-arena r 1.5)) (return 21))
    (unless (take-tuple (with-arena r (tuple 7 -1))) (return 22))
    (unless (take-pair (with-arena r (Pair 7 -1))) (return 23))
    (unless (take-arr (with-arena r (array 1 200))) (return 24))
    0))

(define (check-with-res-forms) : i64
  (let
    [b3 : (Box i64) (with ([x 0 cleanup-id]) (box -1))]
    [e3 : E2 (with ([x 0 cleanup-id]) (Tag -1))]
    [e3b : E2 (with ([x 0 cleanup-id]) Empty)]
    [u3 : u8 (with ([x 0 cleanup-id]) 200)]
    [f3 : f32 (with ([x 0 cleanup-id]) 1.5)]
    [t3 : (Tuple u8 i64) (with ([x 0 cleanup-id]) (tuple 7 -1))]
    [p3 : Pair (with ([x 0 cleanup-id]) (Pair 7 -1))]
    [a3 : (Array u8 2) (with ([x 0 cleanup-id]) (array 1 200))]
    (set! b3 (with ([x 0 cleanup-id]) (box -1)))
    (set! e3 (with ([x 0 cleanup-id]) (Tag -1)))
    (set! u3 (with ([x 0 cleanup-id]) 200))
    (set! f3 (with ([x 0 cleanup-id]) 1.5))
    (set! t3 (with ([x 0 cleanup-id]) (tuple 7 -1)))
    (set! p3 (with ([x 0 cleanup-id]) (Pair 7 -1)))
    (set! a3 (with ([x 0 cleanup-id]) (array 1 200)))
    (unless (take-box b3) (return 25))
    (unless (take-e2 e3) (return 26))
    (unless (take-e2 e3b) (return 27))
    (unless (take-u8 u3) (return 28))
    (unless (take-f32 f3) (return 29))
    (unless (take-tuple t3) (return 30))
    (unless (take-pair p3) (return 31))
    (unless (take-arr a3) (return 32))
    (unless (take-box (with ([x 0 cleanup-id]) (box -1))) (return 33))
    (unless (take-e2 (with ([x 0 cleanup-id]) (Tag -1))) (return 34))
    (unless (take-e2 (with ([x 0 cleanup-id]) Empty)) (return 35))
    (unless (take-u8 (with ([x 0 cleanup-id]) 200)) (return 36))
    (unless (take-f32 (with ([x 0 cleanup-id]) 1.5)) (return 37))
    (unless (take-tuple (with ([x 0 cleanup-id]) (tuple 7 -1))) (return 38))
    (unless (take-pair (with ([x 0 cleanup-id]) (Pair 7 -1))) (return 39))
    (unless (take-arr (with ([x 0 cleanup-id]) (array 1 200))) (return 40))
    0))

(define (check-returns) : i64
  (unless (take-u8 (ret-in-arena-u8 (arena.make))) (return 41))
  (unless (take-f32 (ret-in-arena-f32 (arena.make))) (return 42))
  (unless (take-arr (ret-in-arena-arr (arena.make))) (return 43))
  (unless (take-e2 (ret-with-arena-e2)) (return 44))
  (unless (take-e2 (ret-with-arena-empty)) (return 45))
  (unless (take-u8 (ret-with-arena-u8)) (return 46))
  (unless (take-f32 (ret-with-arena-f32)) (return 47))
  (unless (take-tuple (ret-with-arena-tuple)) (return 48))
  (unless (take-pair (ret-with-arena-pair)) (return 49))
  (unless (take-arr (ret-with-arena-arr)) (return 50))
  (unless (take-box (ret-with-res-box)) (return 51))
  (unless (take-e2 (ret-with-res-e2)) (return 52))
  (unless (take-e2 (ret-with-res-empty)) (return 53))
  (unless (take-u8 (ret-with-res-u8)) (return 54))
  (unless (take-f32 (ret-with-res-f32)) (return 55))
  (unless (take-tuple (ret-with-res-tuple)) (return 56))
  (unless (take-pair (ret-with-res-pair)) (return 57))
  (unless (take-arr (ret-with-res-arr)) (return 58))
  0)

(define (main) : i64
  (tl_arena_poison_enable)
  (unless (check-in-arena-box) (return 99))
  (let
    [r1 (check-in-arena-forms)]
    (when (!= r1 0) (return r1)))
  (let
    [r2 (check-with-arena-forms)]
    (when (!= r2 0) (return r2)))
  (let
    [r3 (check-with-res-forms)]
    (when (!= r3 0) (return r3)))
  (check-returns))