;; Declares a `Token` with the same name as the other owner module but its own
;; cleanup, and specializes a vector of it here.
(import stdlib.vector)

(define token-cleanups : i64
  0)

(define (drop-token-value [_value : i64]) : unit
  (set! token-cleanups (+ token-cleanups 10)))

(defstruct Token
  (:cleanup cleanup-token)
  (value i64 (:cleanup drop-token-value)))

(import (vector.vector Token) as token_vec)

(define (run) : i64
  (begin
    (with
      ([tokens (token_vec.new) token_vec.cleanup-vec])
      (token_vec.push-ref! (&mut tokens) (Token 1)))
    token-cleanups))