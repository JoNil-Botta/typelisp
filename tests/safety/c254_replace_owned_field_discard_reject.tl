;; #11146: discarding the cleanup-required old value returned by replace! on an
;; (:owned) field must still be rejected as a leaked cleanup obligation.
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
  (let
    [acc : i64 0]
    (with
      ([x (Mid 1 (Leaf 2) (Leaf 3)) close-mid])
      (replace! x.b (Leaf 4))
      (set! acc x.b.id))
    acc))