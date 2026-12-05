;; #10397: inner reborrows through inner2 and t through inner; reassigning inner2 does not end t's loan of h.slot, so the write to h.slot conflicts (Rust E0506).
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
    [inner2 (&mut (deref h.slot))]
    [inner (&mut (deref inner2))]
    [t (&mut (deref inner))]
    (begin
      (set! inner2 (&mut (deref q)))
      (set! (deref h.slot) 5)
      (put t)
      (set! (deref inner2) 2)
      0)))

(define (main) : i64
  0)