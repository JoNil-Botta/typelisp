;; #10838: a `try` in a later constructor argument cannot leak an earlier
;; owned argument's cleanup obligation.
(define closed : i64
  0)

(define (close-fd [fd : i64]) : unit
  (set! closed (+ closed fd)))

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
  (OkP (Pair (try (mk x)) (try (mk y)))))

(define (main) : i64
  (match (pair 5 -1)
    [(OkP p) (close-pair p)]
    [(ErrP e) unit])
  closed)