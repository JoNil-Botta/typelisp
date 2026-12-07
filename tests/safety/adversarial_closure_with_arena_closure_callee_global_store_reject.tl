;; A with-arena closure is passed to a callee that stores function values in a global.
(define (zero) : i64
  0)

(define kept : (-> i64)
  zero)

(define (keep [f : (-> i64)]) : unit
  (set! kept f))

(define (main) : i64
  (let
    [n : i64 42]
    (with-arena
      phase
      (keep
        (lambda () : i64
          n))))
  (kept))