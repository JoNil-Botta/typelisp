;; #10291: moving the outer reference moves the way to the inner referent too:
;; `(deref (deref alias))` would write the place `inner` reborrows.
(define (exercise [x : (&mut a (&mut b i64))]) : i64
  (let
    [inner (&mut (deref (deref x)))]
    [alias x]
    (set! (deref (deref alias)) 7)
    (deref inner)))

(define (main) : i64
  0)