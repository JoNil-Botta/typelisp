;; #10291: borrowing a struct exclusively reaches what the `&mut` it holds
;; reaches, while `inner` reborrows that referent.
(defstruct Holder
  (:lifetimes r)
  (slot (&mut r i64)))

(define (poke [h : (&mut a (Holder r))]) : unit
  (set! (deref h.slot) 7))

(define (exercise [h : (Holder r)]) : i64
  (let
    [inner (&mut (deref h.slot))]
    (poke (&mut h))
    (deref inner)))

(define (main) : i64
  0)