;; #10291: moving a tuple moves the `&mut` it holds while a reborrow of that
;; slot's referent is live.
(define (exercise [t : (Tuple (&mut r i64) i64)]) : i64
  (let
    [inner (&mut (deref (tuple-ref t 0)))]
    [alias t]
    (set! (deref (tuple-ref alias 0)) 7)
    (deref inner)))

(define (main) : i64
  0)