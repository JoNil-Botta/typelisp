;; #10635: storing a DefStruct that contains a Box through a `&mut` or
;; `ptr-write!` under with-scratch must still be rejected with E0205.
(defstruct Holder
  (item (Box i64)))

(define (write-holder! [out : (&mut s Holder)] [n : i64]) : unit
  (set! (deref out) (Holder (box n))))

(define (main) : i64
  (let
    [h : Holder (Holder (box 1))]
    (with-scratch (write-holder! (&mut h) 42))
    (deref h.item)))