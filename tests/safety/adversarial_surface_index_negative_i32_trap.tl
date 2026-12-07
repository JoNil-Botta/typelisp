;; A negative i32 index traps.
(define g : i32
  0)

(define (main) : i64
  (set! g (cast -1 : i32))
  (let
    [a : (Array i64 4) (array 1 2 3 4)]
    (array-ref a g)))