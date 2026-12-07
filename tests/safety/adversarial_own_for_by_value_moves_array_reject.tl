;; A by-value for loop over an owned array moves it.
(import stdlib.string)

(define (main) : i64
  (let
    [xs : (Array String 2)
      (array (string.int->string 1) (string.int->string 22))]
    [acc : i64 0]
    (for [x xs]
      (set! acc (+ acc (string.string-length (& x)))))
    (+ acc (string.string-length (& (array-ref xs 0))))))