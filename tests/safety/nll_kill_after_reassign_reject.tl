;; #10397: a reborrow taken after the overwrite conflicts with a write through the new referent.
(defstruct Holder
  (:lifetimes r)
  (slot (&mut r i64)))

(defstruct Node
  (:lifetimes r)
  (v i64))

(define (f [p : (&mut r i64)] [q : (&mut r i64)] [c : bool]) : i64
  (let
    [h (Holder p)]
    (begin
      (set! h.slot q)
      (let
        [inner (&mut (deref h.slot))]
        (begin
          (set! (deref h.slot) 2)
          (set! (deref inner) 3)
          0)))))

(define (main) : i64
  0)