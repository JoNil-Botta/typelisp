;; The joined element type is the local's lifetime: the array cannot leave the
;; local's scope as the caller's lifetime (#9089).
(define (probe [xs : (& a (Array i64 2))]) : (Array (& a i64) 2)
  (let
    [z : i64 7]
    [refs (array (& (array-ref xs 0)) (& z))]
    refs))

(define (main) : i64
  (let
    [xs : (Array i64 2) (array 1 2)]
    [refs (probe (& xs))]
    (deref (array-ref refs 1))))