;; #10397: a conditional overwrite of a local reference keeps the loan after the join.
(defstruct Holder
  (:lifetimes r)
  (slot (&mut r i64)))

(defstruct Node
  (:lifetimes r)
  (v i64))

(define (f [p : (&mut r i64)] [q : (&mut r i64)] [c : bool]) : i64
  (let
    [cur p]
    [inner (&mut (deref cur))]
    (begin
      (when c (set! cur q))
      (set! (deref cur) 2)
      (set! (deref inner) 3)
      0)))

(define (main) : i64
  0)