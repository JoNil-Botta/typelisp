;; A String temporary lives until its call returns, so it cannot be stored into
;; a box pinned to the caller's lifetime (#9087).
(import stdlib.string)

(defstruct SBox
  (:lifetimes t)
  (value (& t str)))

(define (store [v : (& t str)] [target : (&mut r (SBox t))]) : unit
  (set! target.value v))

(define (mk) : String
  (string.concat "temporary " "string"))

(define (probe [target : (&mut r (SBox a))]) : unit
  (store (mk) target))

(define (main) : i64
  0)