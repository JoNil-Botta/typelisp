;; #10669: an unaliased generated import is shadowed by the importer's own
;; declarations (SPEC 4.4), here declared after the import. The local `Vec`
;; type and constructor and the local `len` win; the import's other names stay
;; visible.
(import stdlib.vector)
(import (vector.vector i64))

(defstruct Vec
  (x i64))

(define (len [x : i64]) : i64
  (+ x 1))

(define (main) : i64
  (let
    [v : Vec (Vec 38)]
    [xs (new)]
    (push! xs 2)
    (+ (len v.x) (get (& xs) 0 0) 1)))