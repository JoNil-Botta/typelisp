;; #10397: an overwrite on one branch only kills on that path; the join keeps the loan.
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
      (if c
        (set! h.slot q)
        unit)
      (set! (deref h.slot) 2)
      (set! (deref inner) 3)
      0)))

(define (main) : i64
  0)