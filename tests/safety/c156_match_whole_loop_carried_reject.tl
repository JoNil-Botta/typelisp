;; #10517: an owner bound outside a loop cannot be taken whole by a match arm on every trip.
(define cleaned : i64
  0)

(define (record [digit : i64]) : unit
  (set! cleaned (+ (* 10 cleaned) digit)))

(defstruct Token
  (:cleanup cleanup-token)
  (digit i64 (:cleanup record)))

(define (main) : i64
  (let
    [m (Token 5)]
    [k : i64 0]
    (while (< k 2)
      (match m
        [t (cleanup-token t)])
      (set! k (+ k 1))))
  cleaned)