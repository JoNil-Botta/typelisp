;; #9256: the same store with the inner arena renamed. The holder belongs to
;; the outer arena, so a borrow of the inner arena's box cannot be stored in it.
(defstruct Holder
  (:lifetimes a)
  (value (& a i64)))

(define (main) : i64
  (with-arena
    phase
    (let
      [keep : (Box i64) (box 1)]
      [holder : (Holder phase) (Holder (& (deref keep)))]
      (with-arena
        inner
        (let
          [fresh : (Box i64) (box 41)]
          ; Must fail: `fresh` ends with `inner`, before `holder`.
          (set! holder.value (& (deref fresh)))
          (deref holder.value)))
      (deref holder.value))))