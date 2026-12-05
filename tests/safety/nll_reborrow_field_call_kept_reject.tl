;; #10397: a reborrow of h.slot kept through a call result outlives later writes to h.slot's referent (Rust E0506).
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
    [x (keep (&mut (deref h.slot)))]
    (begin
      (set! (deref h.slot) 2)
      (set! (deref x) 1)
      0)))

(define (main) : i64
  0)