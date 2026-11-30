;; #9256: a nested `with-arena` spelled like the outer one. A borrow of the
;; inner arena's box is stored into a holder of the outer arena and read after
;; the inner arena resets. The two forms are two arenas whatever they are
;; called; the reused name is rejected at entry (SPEC 5.16), and with that rule
;; lifted the ownership graph rejects the read by the arena's identity
;; (`arena-lender-same-name-field-store`).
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
        phase
        (let
          [fresh : (Box i64) (box 41)]
          (set! holder.value (& (deref fresh)))
          (deref holder.value)))
      ; Must fail: `fresh` was allocated in the inner arena, which has reset.
      (deref holder.value))))