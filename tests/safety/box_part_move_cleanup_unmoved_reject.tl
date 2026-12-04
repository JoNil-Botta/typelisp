;; #9292 twin: token 0 moves out of the box, and the obligation token 1 still
;; holds is never discharged.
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
    (cleanup-token a))
  cleaned)