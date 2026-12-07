;; A reference-capturing closure is stored into a global.
(define (zero) : i64
  0)

(define kept : (-> i64)
  zero)

(define (fill) : unit
  (let
    [n : i64 42]
    [r : (& n i64) (& n)]
    (set!
      kept
      (lambda () : i64
        (deref r)))))

(define (main) : i64
  (fill)
  (kept))