;; #10397: when c is false on every trip inner keeps its first referent h.slot past the loop, so the reborrow through inner conflicts with the write to h.slot (Rust E0506).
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
          (when c (set! inner (&mut (deref q))))
          (set! i (+ i 1))))
      (set! (deref h.slot) 2)
      (set! (deref (&mut (deref inner))) 1)
      0)))

(define (main) : i64
  0)