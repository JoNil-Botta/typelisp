;; A str-cat result built from arena-owned and borrowed operands is owned by
;; the arena and cannot be returned out of it (#9161).
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.string)

(define (escape [view : (& str)]) : String
  (with-arena
    phase
    (let
      [local : String (string.int->string 7)]
      (str_cat.str-cat local view))))

(define (main) : i64
  0)