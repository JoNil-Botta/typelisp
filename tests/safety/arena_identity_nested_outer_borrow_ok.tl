;; #9256 twin: inside the inner arena the holder is given a borrow of the
;; outer arena's box. Nothing it holds was allocated in the inner arena, so it
;; is read after the inner arena resets.
(defstruct Holder
  (:lifetimes a)
  (value (& a i64)))

(define (main) : i64
  (with-arena
    phase
    (let
      [keep : (Box i64) (box 41)]
      [other : (Box i64) (box 1)]
      [holder : (Holder phase) (Holder (& (deref other)))]
      [inner-value : i64
        (with-arena
          inner
          (let
            [fresh : (Box i64) (box 1)]
            (set! holder.value (& (deref keep)))
            (deref fresh)))]
      (+ inner-value (deref holder.value)))))