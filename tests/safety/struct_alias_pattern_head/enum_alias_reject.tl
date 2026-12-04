;; enum_alias_reject.tl - Regression for #10636: a selected alias of an enum
;; names that enum, so it does not match a scrutinee of the struct `sdefs/Pt`.
(import sdefs.mk)
(import sdefs.E as Pt)

(define (main) : i64
  (match (mk)
    [(Pt x y) (+ x y)]))