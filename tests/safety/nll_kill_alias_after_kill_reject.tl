;; #10397: a reborrow of the killed reborrow still conflicts with a write through its parent.
(defstruct Holder
  (:lifetimes r)
  (slot (&mut r i64)))

(defstruct Node
  (:lifetimes r)
  (v i64))

(defstruct Two
  (:lifetimes r)
  (a (&mut r i64))
  (b (&mut r i64)))

(define (f [p : (&mut r i64)] [q : (&mut r i64)] [c : bool]) : i64
  (let
    [h (Holder p)]
    [inner (&mut (deref h.slot))]
    [inner2 (&mut (deref inner))]
    (begin
      (set! h.slot q)
      (set! (deref inner) 1)
      (set! (deref inner2) 2)
      0)))

(define (main) : i64
  0)