;; A &mut of a parent field conflicts with a borrow of its child.
(defstruct In
  (x i64)
  (y i64))

(defstruct Out
  (inner In)
  (z i64))

(define (main) : i64
  (let
    [o : Out (Out (In 1 2) 3)]
    [r : (& o i64) (& o.inner.x)]
    [m : (&mut o In) (&mut o.inner)]
    (set! (deref m) (In 9 9))
    (deref r)))