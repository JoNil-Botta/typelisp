;; A moved field reinitialized before the whole use is accepted.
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
    (set! s.a (string.int->string 77))
    (eatS s)))