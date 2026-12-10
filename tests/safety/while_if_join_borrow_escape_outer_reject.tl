;; #11144 negative: a lifetime-parameterized struct built from loop-local
;; borrows across an if join must still be rejected if stored into a
;; loop-outer binding and read after the loop.
(defstruct Cell
  (tag i64)
  (bx (Box i64)))

(defstruct View
  (:lifetimes a)
  (r (& a Cell))
  (n i64))

(define (main) : i64
  (let
    [seed : Cell (Cell 0 (box 1))]
    [outer (View (& seed) 0)]
    [i : i64 0]
    (while (< i 2)
      (+= i 1)
      (let
        [ca : Cell (Cell 1 (box 2))]
        [cb : Cell (Cell 3 (box 4))]
        (set!
          outer
          (if (< i 2)
            (View (& ca) 5)
            (View (& cb) 6)))))
    (+ outer.n (deref outer.r.bx))))