;; A scalar-capturing closure may be stored in a global by a callee.
(define (zero) : i64
  0)

(define kept : (-> i64)
  zero)

(define (keep [f : (-> i64)]) : unit
  (set! kept f))

(define (fill) : unit
  (let
    [n : i64 42]
    (keep
      (lambda () : i64
        n))))

(define (main) : i64
  (fill)
  (kept))