(define cleaned : i64
  0)

(define (record [v : i64]) : unit
  (set! cleaned (+ cleaned v)))

(defstruct Token
  (:cleanup cleanup-token)
  (n i64 (:cleanup record)))

(defenum Outcome
  (Ok (Array i64 2))
  (Err i64))

(define (probe [r : Outcome]) : Outcome
  (for [t (array (Token 1))]
    [n (try r)]
    (cleanup-token t))
  (Outcome.Ok (array 1 2)))

(define (main) : i64
  0)