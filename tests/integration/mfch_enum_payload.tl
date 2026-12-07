(define n : i64
  0)

(define (h [x : i64]) : unit
  (set! n (+ n x)))

(defmacro (gen) : Decls
  `(defenum E
    (:cleanup close-e)
    (V i64 (:cleanup h))
    (W)))

(gen)

(define (main) : i64
  (let
    [e : E (V 4)]
    (close-e e))
  n)