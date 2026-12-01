;; #10291: a move in an `if` tail is a move on that path.
(define (exercise [c : bool] [x : (&mut r i64)] [y : (&mut r i64)]) : i64
  (let
    [inner (&mut (deref x))]
    [alias
      (if c
        x
        y)]
    (set! (deref alias) 7)
    (deref inner)))

(define (main) : i64
  0)