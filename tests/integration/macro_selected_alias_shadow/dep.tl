(define (helper) : i64
  7)

(define base : i64
  30)

(defstruct Point
  (x i64)
  (y i64))

(defmacro (five) : i64
  `5)

;; Declarations spelled like the importer's aliases; never selected.
(define (hh) : i64
  99)

(define kk : i64
  1)

(defstruct Pp
  (x i64)
  (y i64)
  (z i64))

(defmacro (mm) : i64
  `50)