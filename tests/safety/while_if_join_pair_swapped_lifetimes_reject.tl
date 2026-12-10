;; #11144 negative: reassigning a multi-lifetime struct from swapped lifetimes
;; must not redirect a projected field read by lifetime-name set alone and drop
;; the loan stored at that field position.
(defstruct Cell
  (bx (Box i64)))

(defstruct Pair
  (:lifetimes a b)
  (r (& a Cell))
  (s (& b Cell)))

(define (main) : i64
  (let
    [ca : Cell (Cell (box 10))]
    [cb : Cell (Cell (box 20))]
    [cc : Cell (Cell (box 30))]
    [v : (Pair cc cb) (Pair (& ca) (& cb))]
    (set! v (Pair (& cb) (& ca)))
    (let
      [out v.s]
      (let
        [_dropped : Cell ca]
        0)
      (deref out.bx))))