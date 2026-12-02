;; Reject twin of borrow_field_through_ref_ref: a reborrow through the
;; references is bounded by the outer one, so it cannot be returned at the
;; holder's lifetime.
(defstruct Holder
  (:lifetimes r)
  (slot (&mut r i64)))

(define (exercise [x : (&mut s (&mut t (Holder r)))]) : (&mut r i64)
  (&mut (deref (deref x).slot)))

(define (main) : i64
  0)