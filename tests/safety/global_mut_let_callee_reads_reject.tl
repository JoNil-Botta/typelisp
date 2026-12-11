;; #11464: a let-bound `&mut` of a global element is exclusive: a callee read
;; of the same global while it is live is rejected.
(define counts : (Array i64 4)
  (array 0 0 0 0))

(define (rd) : i64
  (array-ref counts 0))

(define (main) : i64
  (let
    [m (&mut (array-ref counts 0))]
    [v (rd)]
    (set! (deref m) (+ v 1))
    (array-ref counts 0)))