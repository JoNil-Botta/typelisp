;; #11146: replace! of the with owner root itself must remain rejected.
(define (note [_id : i64]) : unit
  unit)

(defstruct Leaf
  (:cleanup close-leaf)
  (id i64 (:cleanup note)))

(defstruct Mid
  (:cleanup close-mid)
  (tag i64)
  (a Leaf (:owned))
  (b Leaf (:owned)))

(define (main) : i64
  (with
    ([x (Mid 1 (Leaf 2) (Leaf 3)) close-mid])
    (close-mid (replace! x (Mid 2 (Leaf 4) (Leaf 5))))
    x.b.id))