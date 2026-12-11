;; A later element's hint from the candidate never decides its type: the
;; nested tuple keeps the local's concrete lifetime and the literal's i64
;; (#9089). The mismatched annotation renders the inferred type.
(define (probe [xs : (& a (Array i64 2))]) : i64
  (let
    [z : i64 7]
    [refs (array (tuple (& (array-ref xs 0)) (cast 1 : i64)) (tuple (& z) 2))]
    [shown : bool refs]
    0))

(define (main) : i64
  (let
    [xs : (Array i64 2) (array 1 2)]
    (probe (& xs))))