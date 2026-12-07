;; A reference to a loop-body local must not be carried out of the loop.
(import stdlib.string)

(define (main) : i64
  (let
    [base : String "x"]
    [cur : (& base str) (& base)]
    [i : i64 0]
    (while (< i 3)
      (let
        [s : String (string.int->string (* i 1000))]
        (set! cur (& s)))
      (set! i (+ i 1)))
    (string.string-length cur)))