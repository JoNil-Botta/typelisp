(define n : i64
  0)

(define (h [x : i64]) : unit
  (set! n (+ n x)))

(defmacro (gen) : Decls
  `(defstruct S
    (:cleanup close-s)
    (a i64 (:cleanup h))))

(gen)