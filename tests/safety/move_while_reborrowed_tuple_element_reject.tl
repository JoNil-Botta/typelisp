;; #10291: moving one `&mut` slot out of a tuple while a reborrow of that
;; slot's referent is live.
(define (exercise [x : (&mut r i64)] [y : (&mut r i64)]) : i64
  (let
    [t (tuple x y)]
    [inner (&mut (deref (tuple-ref t 0)))]
    [alias (tuple-ref t 0)]
    (set! (deref alias) 7)
    (deref inner)))

(define (main) : i64
  0)