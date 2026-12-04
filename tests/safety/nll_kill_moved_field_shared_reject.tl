;; #10397: storing a reborrowed reference into the field it came from moves it while borrowed.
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
    [m (& (deref n))]
    (begin
      (set! h.slot n)
      (set! (deref h.slot) 5)
      (deref m))))

(define (main) : i64
  0)