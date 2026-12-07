;; Moving a payload out leaves the enum partially moved.
(import stdlib.string)

(defenum Two
  (Pair String String))

(define (eat [s : String]) : i64
  (string.string-length (& s)))

(define (eat2 [t : Two]) : i64
  0)

(define (main) : i64
  (let
    [t : Two (Pair (string.int->string 1) (string.int->string 22))]
    (match t
      [(Pair a _) (eat a)])
    (eat2 t)))