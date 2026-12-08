;; A huge u64 index traps.
(define g : u64
  0)

(define (main) : i64
  (set! g (cast -2 : u64))
  (let
    [a : (Array i64 4) (array 1 2 3 4)]
    (array-ref a g)))