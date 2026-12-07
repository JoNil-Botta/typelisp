;; A borrow of boxed storage blocks a store through the box.
(define (main) : i64
  (let
    [b : (Box i64) (box 1)]
    [r : (& b i64) (& (deref b))]
    (set! (deref b) 3)
    (deref r)))