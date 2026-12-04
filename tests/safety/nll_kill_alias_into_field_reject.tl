;; #10397: the field holds a reborrow of the old referent: writing through the old reference while the field is used later conflicts.
(defstruct Holder
  (:lifetimes r)
  (slot (&mut r i64)))

(defstruct Node
  (:lifetimes r)
  (v i64))

(define (f [p : (&mut r i64)] [q : (&mut r i64)] [c : bool]) : i64
  (let
    [h (Holder p)]
    [inner (&mut (deref h.slot))]
    (begin
      (set! h.slot (&mut (deref inner)))
      (set! (deref h.slot) 2)
      (set! (deref inner) 3)
      (set! (deref h.slot) 4)
      0)))

(define (main) : i64
  0)