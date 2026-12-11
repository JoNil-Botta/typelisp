;; An element of the joined array cannot be stored into a caller place of the
;; caller's longer lifetime (#9089).
(define (probe [xs : (& a (Array i64 2))] [out : (&mut o (& a i64))]) : unit
  (let
    [z : i64 7]
    [refs (array (& (array-ref xs 0)) (& z))]
    (set! (deref out) (array-ref refs 1))))

(define (main) : i64
  (let
    [xs : (Array i64 2) (array 1 2)]
    [slot : (& xs i64) (& (array-ref xs 0))]
    (probe (& xs) (&mut slot))
    (deref slot)))