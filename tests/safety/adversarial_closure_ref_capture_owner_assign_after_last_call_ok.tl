;; The referent may be written after the closure's last call.
(define (main) : i64
  (let
    [n : i64 42]
    [r : (& n i64) (& n)]
    [f : (-> i64)
      (lambda () : i64
        (deref r))]
    [k : i64 (f)]
    (set! n 1)
    (+ k (- n 1))))