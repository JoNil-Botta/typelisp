;; #10397: overwriting a local reference kills its referent's loans; the earlier reborrow stays usable.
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
      (set! cur q)
      (set! (deref cur) 2)
      (set! (deref inner) 3)
      0)))

(define (main) : i64
  0)