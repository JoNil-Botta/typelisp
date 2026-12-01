;; #10300: two-phase: the shared reborrow in the argument is dead before the
;; call's exclusive reborrow of the holder is activated.
(defstruct Holder
  (:lifetimes r)
  (slot (&mut r i64)))

(define (peek [h : (& a (Holder r))]) : i64
  (deref h.slot))

(define (poken [h : (&mut a (Holder r))] [v : i64]) : i64
  (set! (deref h.slot) (+ v 2))
  (deref h.slot))

(define (exercise [x : (&mut a (Holder r))]) : i64
  (poken x (peek x)))

(define (wrap [p : (&mut r i64)]) : i64
  (let
    [h : (Holder r) (Holder p)]
    (exercise (&mut h))))

(define (main) : i64
  (let
    [value : i64 40]
    (wrap (&mut value))))