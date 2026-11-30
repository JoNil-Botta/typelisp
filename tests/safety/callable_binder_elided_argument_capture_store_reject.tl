;; #9098: as callable_binder_owned_argument_capture_store_reject, with an
;; elided lifetime.
(defstruct RefBox
  (:lifetimes keep)
  (value (& keep i64)))

(define (main) : i64
  (let
    [inner : i64 1]
    [cell : (RefBox inner) (RefBox (& inner))]
    (let
      [b : (&mut cell (RefBox inner)) (&mut cell)]
      [put
        (lambda ([q : (& i64)]) : unit
          (set! b.value q))]
      (let
        [later : i64 2]
        (put (& later))))
    (deref cell.value)))