;; A function-value identity call would erase a reference-capturing closure's loan.
(define (id [f : (-> i64)]) : (-> i64)
  f)

(define (main) : i64
  (let
    [n : i64 42]
    [r : (& n i64) (& n)]
    [f : (-> i64)
      (lambda () : i64
        (deref r))]
    [g : (-> i64) (id f)]
    (set! n 1)
    (g)))