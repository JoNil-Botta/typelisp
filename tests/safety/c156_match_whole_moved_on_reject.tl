;; #10517: the arm binder owns the value it took whole: moving it into another `let` that never cleans it leaves the obligation undischarged.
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
      [t
        (let
          [u t]
          unit)]))
  cleaned)