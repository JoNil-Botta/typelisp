(import stdlib.comptime)
(import dmh_gm)

(define (limit) : i64
  7)

;; The output's flat import supplies `get`, not the use site.
(defmacro (user) : Decls
  `(begin
    (import (dmh_gm.mk))
    (define (rd) : i64
      (get))))

;; A definition-site binding wins over a same-spelling use-site global, even
;; when the output also has a flat import.
(defmacro (defsite) : Decls
  `(begin
    (import (dmh_gm.mk))
    (define (rd-limit) : i64
      (limit))))

;; A caller splice keeps the caller's bindings.
(defmacro (relay [caller : comptime.Expr]) : Decls
  `(begin
    (import (dmh_gm.mk))
    (define (rd-generated) : i64
      (get))
    (define (rd-caller) : i64
      ,caller)))