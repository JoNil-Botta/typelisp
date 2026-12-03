;; Matching a `let` owner of a cleanup-owning enum by value and moving its
;; owned payload out discharges the shell: the other arm's variant has an
;; empty cleanup plan (#6947).
(define cleaned : i64
  0)

(define (record [n : i64]) : unit
  (set! cleaned (+ cleaned n)))

(defstruct Token
  (:cleanup cleanup-token)
  (n i64 (:cleanup record)))

(defenum Slot
  (:cleanup cleanup-slot)
  (Full Token (:owned))
  (Vacant i64))

(define (take [slot : Slot]) : i64
  (match slot
    [(Full token)
      (cleanup-token token)
      1]
    [(Vacant code) code]))

(define (main) : i64
  (let
    [slot : Slot (Slot.Full (Token 41))]
    (+
      (match slot
        [(Full token)
          (cleanup-token token)
          0]
        [(Vacant code) code])
      (take (Slot.Vacant 0))
      cleaned)))