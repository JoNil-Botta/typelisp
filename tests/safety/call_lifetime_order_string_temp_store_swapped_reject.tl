;; The String temporary row with the box first: argument order cannot change
;; that the temporary dies before the box (#9087).
(import stdlib.string)

(defstruct SBox
  (:lifetimes t)
  (value (& t str)))

(define (store [target : (&mut r (SBox t))] [v : (& t str)]) : unit
  (set! target.value v))

(define (mk) : String
  (string.concat "temporary " "string"))

(define (probe [target : (&mut r (SBox a))]) : unit
  (store target (mk)))

(define (main) : i64
  0)