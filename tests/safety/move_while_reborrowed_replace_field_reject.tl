;; #10291: `replace!` moves the old `&mut` out of the field while `inner`
;; reborrows its referent.
(defstruct Holder
  (:lifetimes r)
  (slot (&mut r i64)))

(define (exercise [x : (&mut a (Holder r))] [n : (&mut r i64)]) : i64
  (let
    [inner (&mut (deref x.slot))]
    [old (replace! x.slot n)]
    (set! (deref old) 7)
    (set! (deref inner) (+ (deref inner) 100))
    (deref inner)))

(define (main) : i64
  0)