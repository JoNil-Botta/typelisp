(define cleaned : i64
  0)

(define (record [digit : i64]) : unit
  (set! cleaned (+ (* 10 cleaned) digit)))

(defstruct Token
  (:cleanup cleanup-token)
  (digit i64 (:cleanup record)))

(defenum Outcome
  (Ok i64)
  (Err i64))

(define (run [result : Outcome]) : Outcome
  (for [token : Token (array (Token 1) (Token 2))]
    (cleanup-token token)
    (let
      [value (try result)]
      (set! cleaned value)))
  (Outcome.Ok cleaned))

(define (main) : i64
  (match (run (Outcome.Err 4))
    [(Ok v) v]
    [(Err v) v]))