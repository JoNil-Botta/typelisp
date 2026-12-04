;; #10397: moving a reference reborrowed into a live holder is rejected before any kill.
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
    [h2 (Holder (&mut (deref n)))]
    (begin
      (set! cur n)
      (set! (deref cur) 5)
      (set! (deref h2.slot) 6)
      0)))

(define (main) : i64
  0)