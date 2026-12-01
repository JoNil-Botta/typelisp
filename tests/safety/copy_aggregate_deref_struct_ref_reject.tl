;; A copy of a struct holding a borrow keeps that borrow's lifetime.
(defstruct View
  (:lifetimes a)
  (n i64)
  (r (& a i64)))

(define (main) : i64
  (let
    [outer : i64 1]
    [slot : (View outer) (View 0 (& outer))]
    (let
      [inner : i64 41]
      [v : (View inner) (View 1 (& inner))]
      ; Must fail: the copy holds a borrow of `inner`, which `slot` outlives.
      (set! slot (deref (& v))))
    (deref slot.r)))