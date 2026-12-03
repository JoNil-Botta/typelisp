;; An arm that takes the shell over hands the payload's obligation to its
;; binder, which must discharge it (#6947).
(define (record [_n : i64]) : unit
  unit)

(defstruct Token
  (:cleanup cleanup-token)
  (n i64 (:cleanup record)))

(defenum Slot
  (:cleanup cleanup-slot)
  (Full Token (:owned))
  (Vacant))

(define (f [slot : Slot]) : i64
  (match slot
    [(Full _token) 1]
    [(Vacant) 0]))

(define (main) : i64
  0)