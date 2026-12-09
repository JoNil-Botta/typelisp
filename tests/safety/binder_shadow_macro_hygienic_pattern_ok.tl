;; #8890: nested hygienic macro match patterns whose structural binder ids
;; shadow an enclosing hygienic local must keep their binder-lifetime alias
;; markers negative so ownership-graph pattern registration skips them cleanly.
(import stdlib.comptime)

(defenum Wrap
  (Mk i64))

(defmacro (unwrap-and-add [v : comptime.Expr] [rest : comptime.Expr]) : i64
  `(match ,v
    [(Wrap.Mk __val) (+ __val ,rest)]))

(define (main) : i64
  (unwrap-and-add (Wrap.Mk 10) (unwrap-and-add (Wrap.Mk 32) 0)))