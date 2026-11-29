(import stdlib.comptime)

(define (get) : i64
  7)

(defenum Own
  (B i64))

(defmacro (forward [name : comptime.Expr] [operand : comptime.Expr]) : Decls
  `(define (,name) : i64
    ,operand))

(defmacro (relay [operand : comptime.Expr]) : Module
  `(begin
    (module generated.decl_scope)
    (define (read) : i64
      ,operand)))

(defmacro (siblings) : Decls
  '(begin
    (define (get) : i64
      11)
    (defenum Choice
      (A i64))))

(defmacro (quoted) : Decls
  '(begin
    (forward quoted-read (get))
    (siblings)))

(defmacro (quasiquoted) : Decls
  `(forward quasiquoted-read (get)))

(defmacro (emit) : Decls
  `(begin
    (import (relay (get)) as relayed)
    (quasiquoted)
    (quoted)
    (define (direct-read) : i64
      (get))
    (define (read-choice) : i64
      (match (Choice.A 11)
        [(Choice.A n) n]))
    (define (read-own) : i64
      (match (Own.B 11)
        [(Own.B n) n]))))