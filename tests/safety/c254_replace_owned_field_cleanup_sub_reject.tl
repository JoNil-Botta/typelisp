;; #11146: replace! of a field with its own (:cleanup) reached through an
;; (:owned) field of a with owner must remain rejected.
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
  (with ([x (Mid 1 (Leaf 2) (Leaf 3)) close-mid]) (replace! x.b.id 9)))