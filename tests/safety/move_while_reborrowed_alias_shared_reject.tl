;; #10291: the moved place is the local reborrow `y`, and the error names it:
;; `inner` still reads the referent the moved reference then writes.
(define (exercise [x : (&mut r i64)]) : i64
  (let
    [y (&mut (deref x))]
    [inner (& (deref y))]
    [z y]
    (set! (deref z) 1)
    (deref inner)))

(define (main) : i64
  (let
    [value : i64 42]
    (exercise (&mut value))))