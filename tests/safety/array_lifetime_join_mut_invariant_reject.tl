;; Mutable references are invariant in their referent: references to a caller
;; holder and a local holder do not join (#9089).
(define (probe [xs : (& a (Array i64 2))]) : i64
  (let
    [z : i64 7]
    [caller (tuple (& (array-ref xs 0)))]
    [local (tuple (& z))]
    [holders (array (&mut caller) (&mut local))]
    (deref (tuple-ref (deref (array-ref holders 1)) 0))))

(define (main) : i64
  (let
    [xs : (Array i64 2) (array 1 2)]
    (probe (& xs))))