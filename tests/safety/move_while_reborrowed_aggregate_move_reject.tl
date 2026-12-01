;; #10291: moving a struct moves the `&mut` it holds, so it conflicts with a
;; live reborrow of that field's referent.
(defstruct Holder
  (:lifetimes r)
  (slot (&mut r i64)))

(define (exercise [h : (Holder r)]) : i64
  (let
    [inner (&mut (deref h.slot))]
    [alias h]
    (set! (deref alias.slot) 7)
    (deref inner)))

(define (main) : i64
  0)