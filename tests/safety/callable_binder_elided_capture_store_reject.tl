;; #9098: as callable_binder_elided_capture_return_reject, storing the call's
;; result.
(defstruct RefBox
  (:lifetimes keep)
  (value (& keep i64)))

(define (store
  [p : (& i64)]
  [long : (& keep i64)]
  [b : (&mut holder (RefBox keep))]) : unit
  (set!
    b.value
    ((lambda ([q : (& i64)]) : (& i64)
        p)
      long)))

(define (main) : i64
  0)