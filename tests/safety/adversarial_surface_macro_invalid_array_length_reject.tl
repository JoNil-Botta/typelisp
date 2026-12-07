;; A Decls macro cannot emit a negative array length.
(import stdlib.comptime)

(defmacro (mk-arr) : Decls
  `(define arr : (Array i64 -1)
    (make-array i64 -1)))

(mk-arr)

(define (main) : i64
  0)