;; #10291 accepted twin: a reference returned by a call moves after the last
;; use of the reborrow of its referent, and a helper takes the moved handle.
(define (id-ref [p : (&mut q i64)]) : (&mut q i64)
  p)

(define (exercise [x : (&mut r i64)]) : i64
  (let
    [handle (id-ref x)]
    [inner (&mut (deref handle))]
    [_set : unit (set! (deref inner) 40)]
    [alias handle]
    [back (id-ref alias)]
    (set! (deref back) (+ (deref back) 2))
    (deref back)))

(define (main) : i64
  (let
    [value : i64 0]
    (exercise (&mut value))))