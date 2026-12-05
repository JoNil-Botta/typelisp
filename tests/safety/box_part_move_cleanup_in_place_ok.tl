;; #9292: token 0 moves out of the box; token 1 keeps its obligation and is
;; cleaned where it is (exit 12).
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
    (cleanup-token a)
    (cleanup-token (tuple-ref (deref t) 1)))
  cleaned)