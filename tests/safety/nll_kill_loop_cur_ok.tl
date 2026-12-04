;; #10397: `cur = &mut *cur` in a loop: each overwrite kills the previous trip's loan.
(defstruct Holder
  (:lifetimes r)
  (slot (&mut r i64)))

(defstruct Node
  (:lifetimes r)
  (v i64))

(define (f [p : (&mut r i64)] [q : (&mut r i64)] [c : bool]) : i64
  (let
    [cur p]
    [i 0]
    (begin
      (while (< i 3)
        (begin
          (set! cur (&mut (deref cur)))
          (set! i (+ i 1))))
      (set! (deref cur) 1)
      0)))

(define (main) : i64
  0)