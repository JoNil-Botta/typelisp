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
    [tp (tuple (Res (Token 1) 9) (Token 2))]
    [a (tuple-ref tp 0).t]
    (cleanup-token a)
    (set! (tuple-ref tp 0).t (Token 3))
    (cleanup-res (tuple-ref tp 0))
    (cleanup-token (tuple-ref tp 1)))
  (- cleaned 1900))