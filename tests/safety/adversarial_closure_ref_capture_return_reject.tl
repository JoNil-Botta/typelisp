;; A closure capturing a parameter reference is returned past the borrow.
(define (mk [x : (& i64)]) : (-> i64)
  (lambda () : i64
    (deref x)))

(define (main) : i64
  (let
    [f : (-> i64)
      (let
        [n : i64 42]
        (mk (& n)))]
    (f)))