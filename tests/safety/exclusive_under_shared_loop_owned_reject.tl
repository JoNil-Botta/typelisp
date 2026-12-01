;; #10326: an owned holder: a store through `h.slot` in a loop whose next
;; iteration still reads `shared`.
(defstruct Holder
  (:lifetimes r)
  (slot (&mut r i64)))

(define (exercise [h : (Holder r)]) : i64
  (let
    [shared (& h)]
    [i : i64 0]
    [acc : i64 0]
    (while (< i 2)
      (set! acc (deref shared.slot))
      (set! (deref h.slot) i)
      (set! i (+ i 1)))
    acc))

(define (main) : i64
  0)