;; #10291: `replace!` moves the old `*x` out with the `&mut` it holds while
;; `inner` reborrows that slot's referent: `old.slot` and `inner` would both
;; write one place.
(defstruct Holder
  (:lifetimes r)
  (slot (&mut r i64)))

(define (exercise [x : (&mut a (Holder r))] [n : (&mut r i64)]) : i64
  (let
    [inner (&mut (deref x.slot))]
    [old (replace! (deref x) (Holder n))]
    (set! (deref old.slot) 7)
    (set! (deref inner) (+ (deref inner) 100))
    (deref inner)))

(define (main) : i64
  0)