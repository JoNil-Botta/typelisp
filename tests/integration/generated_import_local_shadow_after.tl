;; #10669: an unaliased generated import is shadowed by the importer's own
;; declarations (SPEC 4.4), here declared before the import. The local `Vec`
;; type and constructor and the local `len` win.
(import stdlib.vector)

(defstruct Vec
  (x i64))

(define (len [x : i64]) : i64
  (+ x 1))

(import (vector.vector i64))

(define (main) : i64
  (let
    [v : Vec (Vec 40)]
    (+ (len v.x) 1)))