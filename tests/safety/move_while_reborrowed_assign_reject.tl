;; #10291: assigning the parameter to another reference binder moves it while
;; the reborrow of its referent is live.
(define (exercise [x : (&mut r i64)] [y : (&mut r i64)]) : i64
  (let
    [inner (&mut (deref x))]
    (set! y x)
    (set! (deref y) 7)
    (deref inner)))

(define (main) : i64
  0)