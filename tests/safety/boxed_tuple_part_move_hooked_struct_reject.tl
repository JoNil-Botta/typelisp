(define cleaned : i64
  0)

(define (record [digit : i64]) : unit
  (set! cleaned (+ (* 10 cleaned) digit)))

(defstruct Token
  (:cleanup cleanup-token)
  (digit i64 (:cleanup record)))

(defstruct Res
  (:cleanup cleanup-res)
  (t Token (:owned))
  (fd i64 (:cleanup record)))

(define (main) : i64
  (let
    [bx (box (tuple (Res (Token 1) 9) (Token 2)))]
    [a (tuple-ref (deref bx) 0).t]
    (cleanup-token a)
    (cleanup-token (tuple-ref (deref bx) 1)))
  cleaned)