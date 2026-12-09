;; #11147(a): storing a with cleanup owner in a tuple reports E0211 at the
;; tuple expression, not the outer let.
(define (note [_id : i64]) : unit
  unit)

(defstruct Leaf
  (:cleanup close-leaf)
  (id i64 (:cleanup note)))

(define (s0 [k : i64]) : i64
  (let
    [acc : i64 0]
    (set! acc (+ acc k))
    (with
      ([x (Leaf 1) close-leaf])
      (set! acc (+ acc x.id))
      (let
        [vt (tuple x 1)]
        unit))
    acc))

(define (main) : i64
  (s0 1))