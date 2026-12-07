;; Helper for adversarial_types_* (#7063): a template, a match and expression
;; macros whose bare variants must resolve against this module's `Color`.
(module adversarial_types_dep_tpl_colors)

(defenum Color
  (Red)
  (Green)
  (Blue i64))

(define (score [c : Color]) : i64
  (match c
    [Red 1]
    [Green 2]
    [(Blue n) n]))

(define (mk [comptime T : type] [x : T]) : Color
  (Blue 3))

(define (score-t [comptime T : type] [c : Color]) : i64
  (match c
    [Red 1]
    [Green 2]
    [(Blue n) n]))

(defmacro (blue3) : Expr
  `(Blue 3))

(defmacro (score-blue3) : Expr
  `(score (Blue 3)))