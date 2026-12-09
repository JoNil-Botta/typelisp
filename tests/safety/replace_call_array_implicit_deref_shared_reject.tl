;; #9051: implicit-deref replace! through a &-returning call is rejected.
(define (peek [value : (& value (Array i64 2))]) : (& value (Array i64 2))
  value)

(define (main) : i64
  (let
    [value : (Array i64 2) (array 41 9)]
    [old (replace! (array-ref (peek (& value)) 0) 42)]
    old))