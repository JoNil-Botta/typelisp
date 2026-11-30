(import stdlib.comptime)
(import decl_scope_provider as d)

(define (get) : i64
  7)

(define (caller-value) : i64
  7)

(defmacro (add-imports) : Decls
  '(begin
    (import decl_scope_dep.get)
    (import decl_scope_dep.get as renamed)
    (import decl_scope_dep as d)))

(defmacro (direct) : Decls
  '(begin
    (define (direct-read) : i64
      (+ (get) (+ (renamed) (d.get))))
    (import decl_scope_dep.get)
    (import decl_scope_dep.get as renamed)
    (import decl_scope_dep as d)))

(defmacro (nested [caller : comptime.Expr]) : Decls
  `(begin
    (define (nested-read) : i64
      (+ (get) (+ (renamed) (d.get))))
    (define (shadow-read [renamed : i64]) : i64
      renamed)
    (define (caller-read) : i64
      ,caller)
    (add-imports)))

(defmacro (unrelated) : Decls
  '(define (unrelated-read) : i64
    (+ (get) (d.get))))