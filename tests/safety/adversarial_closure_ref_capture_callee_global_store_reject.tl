;; A reference-capturing closure is passed to a callee that stores function values in a global.
(define (zero) : i64
  0)

(define kept : (-> i64)
  zero)

(define (keep [f : (-> i64)]) : unit
  (set! kept f))

(define (fill) : unit
  (let
    [n : i64 42]
    [r : (& n i64) (& n)]
    (keep
      (lambda () : i64
        (deref r)))))

(define (main) : i64
  (fill)
  (kept))