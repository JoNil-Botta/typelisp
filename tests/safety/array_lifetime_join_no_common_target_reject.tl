;; Two unrelated caller lifetimes: a local outlived by both is in scope, but no
;; element has its type, so no common target is synthesized (#9089).
(define (probe [xs : (& a (Array i64 2))] [ys : (& b (Array i64 2))]) : i64
  (let
    [z : i64 7]
    [refs (array (& (array-ref xs 0)) (& (array-ref ys 0)))]
    (+ z (deref (array-ref refs 0)))))

(define (main) : i64
  (let
    [xs : (Array i64 2) (array 1 2)]
    (probe (& xs) (& xs))))