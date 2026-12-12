(import late as provider)
(import generator)

(defmacro (read-value) : i64
  `(+ extra 2))

(define (before) : i64
  (read-value))

;; Neither a generated module nor a second alias of the same provider
;; changes the free value's owner.
(import (generator.make-ops) as generated)

(defmacro (bring) : Decls
  `(import late as again))

(bring)

(define (main) : i64
  (cond
    [(!= provider.extra again.extra) 1]
    [(!= (before) 42) 2]
    [(!= (read-value) 42) 3]
    [else (generated.invoke generated.step)]))