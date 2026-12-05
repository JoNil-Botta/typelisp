;; #10397: a reborrow of inner kept through a call result outlives inner's reassignment, so the new borrow of h.slot conflicts (Rust E0499).
(defstruct Holder
  (:lifetimes r)
  (slot (&mut r i64)))

(define (keep [x : (&mut r i64)]) : (&mut r i64)
  x)

(define (put [x : (&mut r i64)]) : unit
  (set! (deref x) 1))

(define (f [p : (&mut r i64)] [q : (&mut r i64)] [c : bool]) : i64
  (let
    [h (Holder p)]
    [inner (&mut (deref h.slot))]
    [x (keep (&mut (deref inner)))]
    (begin
      (set! inner (&mut (deref h.slot)))
      (put x)
      (set! (deref inner) 2)
      0)))

(define (main) : i64
  0)