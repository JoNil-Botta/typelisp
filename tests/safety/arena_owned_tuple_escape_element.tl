(import stdlib.string)

(define (escape) : String
  (with-arena
    phase
    (let
      [t : (Tuple String i64) (tuple (string.copy "abc") 39)]
      (tuple-ref t 0))))

(define (main) : i64
  0)