;; #10838: storing a `try` expression into a deferred Array/Box cleanup-owning
;; receiver must not bind `place == -1` as an active call-operand owner.
(define (close-fd [fd : i64]) : unit
  (let
    [_ fd]
    unit))

(defstruct H
  (:cleanup close-h)
  (fd i64 (:cleanup close-fd)))

(defenum HR
  (:cleanup close-hr)
  (:must-use)
  (OkH H (:owned))
  (ErrH i64))

(define (mk [y : bool]) : HR
  (if y
    (OkH (H 2))
    (ErrH 1)))

(define (store-array [y : bool]) : HR
  (let
    [a : (Array H 1) (array (H 1))]
    (close-h (array-ref a 0))
    (set! (array-ref a 0) (try (mk y)))
    (close-h (array-ref a 0))
    (ErrH 0)))

(define (store-array-two [y : bool]) : HR
  (let
    [a : (Array H 2) (array (H 1) (H 2))]
    (close-h (array-ref a 0))
    (close-h (array-ref a 1))
    (set! (array-ref a 0) (try (mk y)))
    (close-h (array-ref a 0))
    (ErrH 0)))

(define (main) : i64
  (match (store-array false)
    [(OkH h) (close-h h)]
    [(ErrH _) unit])
  (match (store-array-two true)
    [(OkH h) (close-h h)]
    [(ErrH _) unit])
  0)