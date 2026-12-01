;; #10326: a local holder: storing through `h.slot` writes a path `shared`
;; still borrows.
(defstruct Holder
  (:lifetimes r)
  (slot (&mut r i64)))

(define (exercise [p : (&mut r i64)]) : i64
  (let
    [h : (Holder r) (Holder p)]
    [shared (& h)]
    (set! (deref h.slot) 7)
    (deref shared.slot)))

(define (main) : i64
  0)