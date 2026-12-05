(defstruct Holder
  (b (Box i64)))

(defstruct Keep
  (:lifetimes a)
  (h (& a Holder))
  (k (Box i64)))

(defstruct Outer
  (:lifetimes a)
  (keep (Keep a)))

(define (main) : i64
  (let
    [h (Holder (box 42))]
    [o (Outer (Keep (& h) (box 1)))]
    [r (& o)]
    [v r.keep]
    (set! h (Holder (box 0)))
    (deref v.h.b)))