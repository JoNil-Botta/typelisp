;; #10291: a reference returned by a call has no named referent, and moving it
;; is still a use of that referent while `inner` reborrows it.
(define (id-ref [p : (&mut q i64)]) : (&mut q i64)
  p)

(define (exercise [x : (&mut r i64)]) : i64
  (let
    [handle (id-ref x)]
    [inner (&mut (deref handle))]
    [alias handle]
    (set! (deref alias) 7)
    (deref inner)))

(define (main) : i64
  (let
    [value : i64 42]
    (exercise (&mut value))))