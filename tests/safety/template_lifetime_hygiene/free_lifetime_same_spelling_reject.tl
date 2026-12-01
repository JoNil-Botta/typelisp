;; The template's free lifetime `a` must not bind the caller's parameter
;; lifetime `a` (#9722): the expansion matches the `b` control and rejects.
(import lm)

(define (g [p : (& a i64)]) : i64
  (lm.view-of p))

(define (main) : i64
  (let
    [v : i64 42]
    (g (& v))))