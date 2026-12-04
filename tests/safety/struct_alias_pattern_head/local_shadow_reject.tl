;; local_shadow_reject.tl - Regression for #10636: a local struct spelled like
;; an imported one is a different struct, so its pattern head does not match a
;; scrutinee of the imported struct.
(import sdefs.Pt as P)

(defstruct Pt
  (x i64)
  (y i64))

(define (main) : i64
  (match (P 40 2)
    [(Pt x y) (+ x y)]))