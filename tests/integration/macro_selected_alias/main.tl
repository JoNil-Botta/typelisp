;; A macro template calls a function through a selected-item import alias
;; (#9707): the call links against the imported item, not the alias spelling.
(import dep.helper as hh)

(defmacro (call-hh) : i64
  `(hh))

(define (main) : i64
  (let
    [other : i64 5]
    (+ other (call-hh))))