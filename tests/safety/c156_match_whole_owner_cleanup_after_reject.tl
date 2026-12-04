;; #10517: the arm took the owner whole, so cleaning the owner again after the match uses a moved value.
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
    (match m
      [t (cleanup-token t)])
    (cleanup-token m))
  cleaned)