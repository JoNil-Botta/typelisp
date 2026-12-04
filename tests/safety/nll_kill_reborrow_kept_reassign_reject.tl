;; #10397: a reborrow through a local reference outlives the reference's overwrite (fails closed today).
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
    [x (&mut (deref inner))]
    (begin
      (set! inner (&mut (deref h.slot)))
      (set! (deref x) 1)
      0)))

(define (main) : i64
  0)