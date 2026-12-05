;; #10397: the loop overwrites inner on every path into its reborrow, so an earlier trip's loan of h.slot is dead at the next trip's borrow (Rust accepts).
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
    [i 0]
    (begin
      (while (< i 3)
        (begin
          (set! inner (&mut (deref h.slot)))
          (set! i (+ i 1))))
      (set! (deref inner) 1)
      0)))

(define (main) : i64
  0)