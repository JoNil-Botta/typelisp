;; #9292: both tokens move out of the box one at a time; each cleanup runs
;; once, in the order called (exit 21).
(define cleaned : i64
  0)

(define (record [digit : i64]) : unit
  (set! cleaned (+ (* 10 cleaned) digit)))

(defstruct Token
  (:cleanup cleanup-token)
  (digit i64 (:cleanup record)))

(define (main) : i64
  (let
    [t (box (tuple (Token 1) (Token 2)))]
    [a (tuple-ref (deref t) 0)]
    [b (tuple-ref (deref t) 1)]
    (cleanup-token b)
    (cleanup-token a))
  cleaned)