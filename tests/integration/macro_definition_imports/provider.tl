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

(defmacro (emit-with-helper [name : comptime.Expr]) : Decls
  `(begin
    (define (generated-helper) : i64
      40)
    (define (,name) : i64
      (+ (generated_consumer.generated-helper) 2))))