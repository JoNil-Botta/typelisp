;; #10517: a match that takes the owner whole and cleans it on only one path of an `if` discharges it on only some paths.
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
    (if (> cleaned 0)
      (match m
        [t (cleanup-token t)])
      unit))
  cleaned)