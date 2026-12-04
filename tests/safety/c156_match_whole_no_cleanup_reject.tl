;; #10517: a match arm that binds a `let` cleanup owner whole but never cleans it leaves the obligation undischarged.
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
      [t unit]))
  cleaned)