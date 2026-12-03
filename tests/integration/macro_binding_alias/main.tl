;; Imported macros whose clause parameters are typed through selected
;; stdlib.comptime aliases expand when called from another module (#9694).
(import lib.binders)

(define (main) : i64
  (-
    (+
      (binders.apply-one [x (cast 40 : i64)] (+ x 2))
      (binders.let-pair [y (cast 10 : i64)] [z (+ y 20)])
      (binders.first-of [5 6]))
    35))