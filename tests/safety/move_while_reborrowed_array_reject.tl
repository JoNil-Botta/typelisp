;; #10291: an array's elements share one referent place; moving the array
;; moves every `&mut` in it while the helper's reborrow of an element is live.
(define (id-ref [p : (&mut q i64)]) : (&mut q i64)
  p)

(define (exercise [xs : (Array (&mut r i64) 2)]) : i64
  (let
    [inner (id-ref (array-ref xs 0))]
    [alias xs]
    (set! (deref (array-ref alias 0)) 7)
    (deref inner)))

(define (main) : i64
  0)