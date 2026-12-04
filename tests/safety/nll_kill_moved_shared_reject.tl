;; #10397: moving a reference while its referent is reborrowed is rejected before any kill.
(defstruct Holder
  (:lifetimes r)
  (slot (&mut r i64)))

(defstruct Node
  (:lifetimes r)
  (v i64))

(define (f [p : (&mut r i64)] [q : (&mut r i64)] [c : bool]) : i64
  (let
    [cur p]
    [n (&mut (deref cur))]
    [m (& (deref n))]
    (begin
      (set! cur n)
      (set! (deref cur) 5)
      (deref m))))

(define (main) : i64
  0)