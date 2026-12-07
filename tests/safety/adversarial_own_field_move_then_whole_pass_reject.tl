;; Moving a field out leaves the struct partially moved.
(import stdlib.string)

(defstruct S
  (a String)
  (b String))

(define (eat [s : String]) : i64
  (string.string-length (& s)))

(define (eatS [s : S]) : i64
  (string.string-length (& s.a)))

(define (main) : i64
  (let
    [s : S (S (string.int->string 1) (string.int->string 22))]
    (eat s.a)
    (eatS s)))