;; #10291: a shared reborrow of the referent is as live as a mutable one: the
;; moved reference may write the place `inner` still reads.
(define (exercise [x : (&mut r i64)]) : i64
  (let
    [inner (& (deref x))]
    [alias x]
    (set! (deref alias) 7)
    (deref inner)))

(define (main) : i64
  (let
    [value : i64 42]
    (exercise (&mut value))))