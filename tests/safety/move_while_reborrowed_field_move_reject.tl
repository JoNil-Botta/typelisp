;; #10291: moving a `&mut` field out of its struct is a use of the field's
;; referent while `inner` reborrows it.
(defstruct Holder
  (:lifetimes r)
  (slot (&mut r i64)))

(define (exercise [h : (Holder r)]) : i64
  (let
    [inner (&mut (deref h.slot))]
    [alias h.slot]
    (set! (deref alias) 7)
    (deref inner)))

(define (main) : i64
  0)