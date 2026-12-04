;; #10397: a reborrow kept across a loop of `cur = &mut *cur` still conflicts with the loop's reborrow.
(defstruct Holder
  (:lifetimes r)
  (slot (&mut r i64)))

(defstruct Node
  (:lifetimes r)
  (v i64))

(defstruct Two
  (:lifetimes r)
  (a (&mut r i64))
  (b (&mut r i64)))

(define (f [p : (&mut r i64)] [q : (&mut r i64)] [c : bool]) : i64
  (let
    [cur p]
    [i 0]
    [keep (&mut (deref cur))]
    [k2 (&mut (deref keep))]
    (begin
      (while (< i 2)
        (begin
          (set! cur (&mut (deref cur)))
          (set! i (+ i 1))))
      (set! (deref keep) 1)
      (set! (deref k2) 2)
      0)))

(define (main) : i64
  0)