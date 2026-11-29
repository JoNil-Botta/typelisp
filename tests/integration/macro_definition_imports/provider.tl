(import deps.values as dep)
(import stdlib.comptime)

(define (own-answer) : i64
  20)

(defmacro (from-full-path) : i64
  `(deps.values.answer))

(defmacro (from-alias) : i64
  `(dep.answer))

(defmacro (from-own-module) : i64
  `(provider.own-answer))

(defmacro (from-splice [value : comptime.Expr]) : i64
  `,value)