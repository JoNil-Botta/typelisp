(define g : i64
  7)

(defmacro (read-global) : i64
  `g)

(define (main) : i64
  (let
    [g : i64 5]
    (+ g (read-global))))