;; #11144: inside a while body, a lifetime-parameterized struct built from
;; local borrows chosen across an if join must be accepted.
(defstruct Cell
  (tag i64)
  (bx (Box i64)))

(defstruct View
  (:lifetimes a)
  (r (& a Cell))
  (n i64))

(define (main) : i64
  (let
    [acc : i64 0]
    [i : i64 0]
    (while (< i 2)
      (+= i 1)
      (begin
        (let
          [ca : Cell (Cell 1 (box 10))]
          [cb : Cell (Cell 3 (box 11))]
          [v
            (if (< i 2)
              (View (& ca) 10)
              (View (& cb) 11))]
          (set! acc (+ acc v.n (deref v.r.bx))))))
    acc))