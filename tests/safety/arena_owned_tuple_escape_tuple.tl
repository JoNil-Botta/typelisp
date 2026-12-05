(import stdlib.string)

(define (escape) : (Tuple String i64)
  (with-arena
    phase
    (let
      [t : (Tuple String i64) (tuple (string.copy "abc") 39)]
      t)))

(define (main) : i64
  0)