;; A str-cat result built from arena-owned and borrowed operands cannot be
;; stored into a place that outlives the arena (#9161).
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.string)

(define (escape [view : (& str)]) : String
  (let
    [kept : String ""]
    (with-arena
      phase
      (set! kept (str_cat.str-cat "<" view (string.int->string 7) ">")))
    kept))

(define (main) : i64
  0)