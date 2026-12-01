;; #9536: a `&mut` helper reborrows the parameter, as it does a plain
;; `(&mut r T)` parameter, so a second call conflicts with the first call's
;; result while that is live.
(import stdlib.arena)

(define (id-ref [p : (&mut q i64)]) : (&mut q i64)
  p)

(define (exercise [_owner : (& (arena.Arena r))] [x : (in r (&mut r i64))]) : i64
  (let
    [a (id-ref x)]
    [b (id-ref x)]
    (set! (deref a) 1)
    (set! (deref b) 2)
    (deref a)))

(define (main) : i64
  0)