;: A one-binding scalar body that returns a borrow of its own local: the
;: reference's lifetime outlives the local's storage.
(define (leak [p : (& a i64)] [n : i64]) : (& a i64)
  (let
    [x : i64 (+ n (deref p))]
    (& x)))

(define (main) : i64
  (let
    [seed : i64 1]
    (deref (leak (& seed) 41))))