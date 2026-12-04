;; #10517: an owner bound in each loop trip and taken whole by a match arm that cleans it.
(define cleaned : i64
  0)

(define (record [digit : i64]) : unit
  (set! cleaned (+ (* 10 cleaned) digit)))

(defstruct Token
  (:cleanup cleanup-token)
  (digit i64 (:cleanup record)))

(define (main) : i64
  (let
    [k : i64 1]
    (while (< k 4)
      (let
        [m (Token k)]
        (match m
          [t (cleanup-token t)]))
      (set! k (+ k 1))))
  cleaned)