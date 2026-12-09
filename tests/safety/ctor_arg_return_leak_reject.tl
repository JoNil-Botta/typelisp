;; #10838: an early `return` inside a later constructor argument cannot leak
;; an earlier cleanup-owning argument.
(define (close-fd [fd : i64]) : unit
  unit)

(defstruct H
  (:cleanup close-h)
  (fd i64 (:cleanup close-fd)))

(defstruct Pair
  (:cleanup close-pair)
  (a H (:owned))
  (b H (:owned)))

(defenum PR
  (:cleanup close-pr)
  (:must-use)
  (OkP Pair (:owned))
  (ErrP i64))

(define (pair [c : bool] [x : i64] [y : i64]) : PR
  (OkP
    (Pair
      (H x)
      (if c
        (return (ErrP 1))
        (H y)))))

(define (main) : i64
  0)