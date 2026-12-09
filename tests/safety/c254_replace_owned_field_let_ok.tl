;; #11146: replace! on an (:owned) field of a let-owned cleanup struct is also
;; sound when both the returned old field and the struct are discharged.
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
    [x : Mid (Mid 1 (Leaf 2) (Leaf 3))]
    (close-leaf (replace! x.b (Leaf 4)))
    (let
      [acc : i64 x.b.id]
      (close-mid x)
      (+ acc closed-sum))))