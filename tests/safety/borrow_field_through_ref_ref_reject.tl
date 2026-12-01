;; Reject twin of borrow_field_through_ref_ref: the exclusive reborrow of
;; `(deref (deref x).slot)` needs unique access to the holder `shared`
;; still borrows.
(defstruct Holder
  (:lifetimes r)
  (slot (&mut r i64)))

(define (exercise [x : (&mut s (&mut s (Holder r)))]) : i64
  (let
    [shared (& (deref (deref x)))]
    [inner (&mut (deref (deref x).slot))]
    (set! (deref inner) 1)
    (deref shared.slot)))

(define (main) : i64
  0)