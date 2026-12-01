(import stdlib.comptime)

(defmacro (add-alias) : Decls
  '(import dmh_dep as d))

(defmacro (add-selected) : Decls
  '(import dmh_dep.get))

(defmacro (canonical-direct) : Decls
  '(begin
    (define (read) : i64
      (dmh_dep.get))
    (import dmh_dep as d)))

(defmacro (canonical-nested) : Decls
  '(begin
    (define (read) : i64
      (dmh_dep.get))
    (add-alias)))

(defmacro (macro-before) : Decls
  '(begin
    (define (read) : i64
      (d.m))
    (import dmh_dep as d)))

(defmacro (macro-after) : Decls
  '(begin
    (import dmh_dep as d)
    (define (read) : i64
      (d.m))))

(defmacro (macro-nested) : Decls
  '(begin
    (define (read) : i64
      (d.m))
    (add-alias)))

(defmacro (qualified-nested) : Decls
  '(begin
    (define (read) : i64
      (d.get))
    (add-alias)))

(defmacro (selected-direct) : Decls
  '(begin
    (define (read) : i64
      (get))
    (import dmh_dep.get)))

(defmacro (selected-nested) : Decls
  '(begin
    (define (read) : i64
      (get))
    (add-selected)))

(defmacro (forward [name : comptime.Expr] [operand : comptime.Expr]) : Decls
  `(define (,name) : i64
    ,operand))

(defmacro (siblings) : Decls
  '(define (sibling-get) : i64
    11))

;; A template name forwarded as a nested output's declaration name stays a
;; plain declaration; its operand resolves to a nested sibling.
(defmacro (forwarded) : Decls
  '(begin
    (forward forwarded-read (sibling-get))
    (siblings)))