;; #10397: the field form of moving a reference reborrowed into a live holder.
(defstruct Holder
  (:lifetimes r)
  (slot (&mut r i64)))

(defstruct Node
  (:lifetimes r)
  (v i64))

(define (f [p : (&mut r i64)] [q : (&mut r i64)] [c : bool]) : i64
  (let
    [h (Holder p)]
    [n (&mut (deref h.slot))]
    [h2 (Holder (&mut (deref n)))]
    (begin
      (set! h.slot n)
      (set! (deref h.slot) 5)
      (set! (deref h2.slot) 6)
      0)))

(define (main) : i64
  0)