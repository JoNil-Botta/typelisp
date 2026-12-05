;; An unknown struct field type is reported at the written type (#8739).
(defstruct Pair
  (left i64)
  (right Nope))

(define (main) : i64
  0)