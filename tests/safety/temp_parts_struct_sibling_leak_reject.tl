;; #10717: projecting one field from a temporary parts-cleanup struct must not
;; leak sibling cleanup-owning fields.
(define (close-fd [fd : i64]) : unit
  (let
    [_ fd]
    unit))

(defstruct H
  (:cleanup close-h)
  (fd i64 (:cleanup close-fd)))

(defstruct Pair
  (:cleanup close-pair)
  (a H (:owned))
  (b H (:owned)))

(define (mk-pair) : Pair
  (Pair (H 1) (H 2)))

(define (main) : i64
  (let
    [first (mk-pair).a]
    (close-h first)
    0))