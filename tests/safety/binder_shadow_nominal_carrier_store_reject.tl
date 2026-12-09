;; #8890: borrowing a let-bound self-named nominal carrier's own field must not
;; store into a caller-lifetime `(& a i64)` slot.
(defstruct Holder
  (:lifetimes a)
  (val i64)
  (r (& a i64)))

(define (leak [h : (Holder a)] [slot : (&mut s (& a i64))]) : unit
  (let
    [a : (Holder a) h]
    (set! (deref slot) (& a.val))))

(define (main) : i64
  0)