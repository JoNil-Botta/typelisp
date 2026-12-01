;; #10326: an owned holder: reborrowing the referent behind `h.slot`
;; exclusively needs unique access to `h`, which `shared` still borrows.
(defstruct Holder
  (:lifetimes r)
  (slot (&mut r i64)))

(define (exercise [h : (Holder r)]) : i64
  (let
    [shared (& h)]
    [inner (&mut (deref h.slot))]
    (set! (deref inner) 7)
    (deref shared.slot)))

(define (main) : i64
  0)