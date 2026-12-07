;; A closure built by a callee inside with-arena is assigned to an outer local.
(import stdlib.arena)

(define (zero) : i64
  0)

(define (mk [n : i64]) : (-> i64)
  (lambda () : i64
    n))

(define (main) : i64
  (let
    [f : (-> i64) zero]
    (with-arena phase (set! f (mk 42)))
    (f)))