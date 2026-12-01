;; Control for #9722: the caller spells its lifetime `b`, so the template's
;; free `a` is unrelated to it.
(import lm)

(define (g [p : (& b i64)]) : i64
  (lm.view-of p))

(define (main) : i64
  (let
    [v : i64 42]
    (g (& v))))