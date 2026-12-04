;; local_enum_reject.tl - Regression for #10636: a pattern head naming a local
;; enum is not rebased onto the scrutinee's module, so it does not match the
;; imported struct `sdefs/Pt`.
(import sdefs.mk)

(defenum Pt
  (A)
  (B i64))

(define (main) : i64
  (match (mk)
    [(Pt x y) (+ x y)]))