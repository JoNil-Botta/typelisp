;; #10838: positive controls where no later argument can exit early after an
;; earlier cleanup-owning argument is constructed.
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

(define (pair-first-try [x : i64] [y : i64]) : PR
  (OkP (Pair (try (mk x)) (H y))))

(define (pair-plain [x : i64] [y : i64]) : Pair
  (Pair (H x) (H y)))

(define (main) : i64
  (match (pair-first-try 20 12)
    [(OkP p) (close-pair p)]
    [(ErrP _) unit])
  (let
    [p2 (pair-plain 4 6)]
    (close-pair p2))
  closed)