;; #11146: replace! on an (:owned) field of a with owner is allowed when the
;; returned old value is discharged, matching close + set!.
(define closed-sum : i64
  0)

(define (note [id : i64]) : unit
  (set! closed-sum (+ closed-sum id)))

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
      (close-leaf (replace! x.b (Leaf 4)))
      (set! acc x.b.id))
    ;; closed: 3 (replaced), then 4 and 2 (close-mid) => 9; acc => 4; total => 13.
    (+ acc closed-sum)))