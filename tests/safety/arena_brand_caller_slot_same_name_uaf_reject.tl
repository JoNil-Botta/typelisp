;; Regression (#8890): a caller slot `(&mut a (RefBox a))` names a caller
;; lifetime `a`, not a same-named parameter `[a : i64]`, so storing an inner
;; arena reference `(& r i64)` into `slot.value` must be rejected (UAF).
(import stdlib.arena)

(defstruct RefBox
  (:lifetimes a)
  (value (& a i64)))

(define (store-into-caller-slot
  [a : i64]
  [ar : (arena.Arena r)]
  [v : (& r i64)]
  [slot : (&mut a (RefBox a))]) : unit
  (set! slot.value v))

(define (main) : i64
  0)