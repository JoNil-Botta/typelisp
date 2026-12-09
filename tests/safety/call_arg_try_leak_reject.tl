;; #10838: a `try` in a later function-call argument cannot leak an earlier
;; cleanup-owning argument.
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

(define (take2 [a : H] [b : H]) : unit
  (begin
    (close-h a)
    (close-h b)))

(define (probe [x : i64] [y : i64]) : HR
  (begin
    (take2 (H x) (try (mk y)))
    (ErrH 0)))

(define (main) : i64
  0)