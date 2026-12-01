(import stdlib.comptime)
(import lec_gm)

;; A generated signature names a type of the output's flat import.
(defmacro (typed) : Decls
  `(begin
    (import (lec_gm.mk))
    (define (rd [c : Cell]) : i64
      c.v)
    (define (go) : i64
      (rd (mkc)))))

;; A generated constructor pattern names a variant of the output's flat import.
(defmacro (matched) : Decls
  `(begin
    (import (lec_gm.mk))
    (define (go) : i64
      (match (mks)
        [(Sq n) n]
        [(Ci _) 0]))))

(defmacro (forward [name : comptime.Expr] [operand : comptime.Expr]) : Decls
  `(define (,name) : i64
    ,operand))

;; A free name handed to a nested Decls output resolves in the output scope.
(defmacro (forwarded) : Decls
  `(begin
    (import (lec_gm.mk))
    (forward go (get))))

;; A dotted free name whose leading alias a later row of the output imports.
(defmacro (dotted) : Decls
  `(begin
    (define (go) : i64
      (d.get))
    (import dmh_dep as d)))

;; A cfg predicate's names are configuration names, not references.
(defmacro (configured) : Decls
  (let
    [cfg-head : comptime.Expr (comptime.expr-var "cfg")]
    `(,cfg-head
      (any linux windows)
      (define (go) : i64
        11))))

(defmacro (gen-alias) : Decls
  `(import lec_dep as d))

(defmacro (gen-inner) : Decls
  `(defstruct Inner
    (v i64)))

;; Generated signatures name a type through an alias a nested output imports.
(defmacro (nested-alias) : Decls
  `(begin
    (define (mk) : d.Cell
      (d.Cell 11))
    (define (rd [c : d.Cell]) : i64
      c.v)
    (define (go) : i64
      (rd (mk)))
    (gen-alias)))

;; A generated payload names a type a nested output declares.
(defmacro (nested-payload) : Decls
  `(begin
    (defenum Choice
      (Has Inner)
      (Nope i64))
    (gen-inner)
    (define (go) : i64
      (match (Has (Inner 11))
        [(Has i) i.v]
        [(Nope n) n]))))