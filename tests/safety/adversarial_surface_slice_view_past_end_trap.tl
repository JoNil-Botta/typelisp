;; An empty view starting past the end traps.
(define g : i64
  0)

(define (main) : i64
  (set! g 5)
  (let
    [a : (Array i64 4) (array 1 2 3 4)]
    [v (slice-view a g 0)]
    (length v)))