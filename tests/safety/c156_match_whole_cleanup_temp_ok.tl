;; #10517: a match arm that binds a cleanup-owning temporary whole and cleans it discharges it.
(define cleaned : i64
  0)

(define (record [digit : i64]) : unit
  (set! cleaned (+ (* 10 cleaned) digit)))

(defstruct Token
  (:cleanup cleanup-token)
  (digit i64 (:cleanup record)))

(define (main) : i64
  (match (Token 7)
    [t (cleanup-token t)])
  cleaned)