;; #10838: a `try` in a later fixed-array operand cannot leak an earlier
;; cleanup-owning operand.
(define (close-fd [fd : i64]) : unit
  unit)

(defstruct H
  (:cleanup close-h)
  (fd i64 (:cleanup close-fd)))

(defenum HR
  (:cleanup close-hr)
  (:must-use)
  (OkH H (:owned))
  (ErrH i64))

(define (mk [fd : i64]) : HR
  (if (< fd 0)
    (ErrH fd)
    (OkH (H fd))))

(define (probe [x : i64] [y : i64]) : HR
  (let
    [arr (array (H x) (try (mk y)))]
    (for [item arr]
      (close-h item))
    (ErrH 0)))

(define (main) : i64
  0)