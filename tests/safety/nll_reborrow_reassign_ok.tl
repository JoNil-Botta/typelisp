;; #10397: a reborrow of a reassigned local reference keeps only the loans its current value holds: the first value's loan ends at the overwrite (Rust accepts).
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
    (begin
      (set! inner (&mut (deref h.slot)))
      (set! (deref inner) 1)
      0)))

(define (main) : i64
  0)