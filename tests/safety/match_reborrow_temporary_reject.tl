;; Re-borrowing a borrow temporary as a match scrutinee is rejected: only a
;; place can be re-borrowed (#11433).
(defenum V
  (Var i64)
  (Unit))

(define (main) : i64
  (let
    [m : V (Var 3)]
    (match (& (& m))
      [(Var id) (+ 0 id)]
      [_ 0])))