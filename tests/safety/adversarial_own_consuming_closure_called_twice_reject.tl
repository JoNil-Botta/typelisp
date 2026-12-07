;; A closure that consumes its capture may only be called once.
(import stdlib.string)

(define (eat [s : String]) : i64
  (string.string-length (& s)))

(define (main) : i64
  (let
    [s : String (string.int->string 123)]
    [f : (-> i64)
      (lambda () : i64
        (eat s))]
    (+ (f) (f))))