;; #10838: a directly constructed cleanup-owning first argument followed by a
;; `try` in the second argument is rejected.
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

(defstruct Pair
  (:cleanup close-pair)
  (a H (:owned))
  (b H (:owned)))

(defenum PR
  (:cleanup close-pr)
  (:must-use)
  (OkP Pair (:owned))
  (ErrP i64))

(define (mk [fd : i64]) : HR
  (if (< fd 0)
    (ErrH fd)
    (OkH (H fd))))

(define (pair [x : i64] [y : i64]) : PR
  (OkP (Pair (H x) (try (mk y)))))

(define (main) : i64
  0)