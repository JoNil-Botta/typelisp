;; #11147(b): "cleanup owner `x` moved before with scope exit" must point at
;; (close-mid x), not at an earlier already-reinitialized field move.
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

(defenum R
  (Ok i64)
  (Err i64))

(define (s0 [k : i64]) : R
  (let
    [acc : i64 0]
    (with
      ([x (Mid 1 (Leaf 2) (Leaf 3)) close-mid])
      (close-leaf x.a)
      (set! x.a (Leaf 4))
      (when (< k 0) (close-mid x) (return (Ok acc))))
    (Ok acc)))

(define (main) : i64
  (match (s0 1)
    [(Ok v) v]
    [(Err e) e]))