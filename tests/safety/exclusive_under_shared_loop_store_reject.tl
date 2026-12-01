;; #10326: `shared` is read by the loop condition, so it is live at the store
;; through `x.slot` by the back edge.
(defstruct Holder
  (:lifetimes r)
  (slot (&mut r i64)))

(define (exercise [x : (&mut a (Holder r))]) : i64
  (let
    [shared (& (deref x))]
    [i : i64 0]
    (while (< (deref shared.slot) 2)
      (set! (deref x.slot) i)
      (set! i (+ i 1)))
    i))

(define (main) : i64
  0)