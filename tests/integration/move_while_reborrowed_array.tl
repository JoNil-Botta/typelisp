;; #10291 accepted twin: an array of `&mut` moves after the last use of a
;; helper's reborrow of one element.
(define (id-ref [p : (&mut q i64)]) : (&mut q i64)
  p)

(define (exercise [xs : (Array (&mut r i64) 2)]) : i64
  (let
    [inner (id-ref (array-ref xs 0))]
    [_set : unit (set! (deref inner) 40)]
    [alias xs]
    (set! (deref (array-ref alias 0)) (+ (deref (array-ref alias 0)) 2))
    (deref (array-ref alias 0))))

(define (wrap [x : (&mut r i64)] [y : (&mut r i64)]) : i64
  (exercise (array x y)))

(define (main) : i64
  (let
    [first : i64 0]
    [second : i64 0]
    (wrap (&mut first) (&mut second))))