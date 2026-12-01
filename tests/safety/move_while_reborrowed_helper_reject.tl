;; #10291: the local handle takes the parameter while `inner` is live; passing
;; it to a helper and writing through the result and `inner` would write one
;; place through two exclusive references.
(define (id-ref [p : (&mut q i64)]) : (&mut q i64)
  p)

(define (exercise [x : (&mut r i64)]) : i64
  (let
    [inner (&mut (deref x))]
    [handle : (&mut r i64) x]
    [back (id-ref handle)]
    (set! (deref back) 1)
    (set! (deref inner) 2)
    (deref back)))

(define (main) : i64
  (let
    [value : i64 42]
    (exercise (&mut value))))