(import colors as c)
(import decoy)

;; The argument type supplies Green. The unrelated free value offset
;; comes from the template's unique lazy import, even under a caller local.
(defmacro (bare) : i64
  `(c.score Green))

(defmacro (call) : i64
  `(c.score (Green)))

(defmacro (sum [x : Expr]) : i64
  `(+ offset ,x))

;; With an integer expected, the same spelling still denotes the free value.
(defmacro (number) : i64
  `(+ Green 1))

(define (main) : i64
  (let
    [offset : i64 1]
    ;; lint-allow: local-name-case -- the caller must shadow the template spelling.
    [Green : i64 99]
    (when (!= (sum offset) 42) (return 3))
    (when (or (!= decoy.Green 77) (!= (number) 78)) (return 4))
    (when (!= Green 99) (return 5))
    (if (= (bare) 2)
      (call)
      6)))