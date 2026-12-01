;; #10291: moving a `&mut` parameter is a use of its referent, so it conflicts
;; with a mutable reborrow of that referent that is still live (Rust E0505).
;; Accepted, the write through `alias` and the read of `inner` would be two
;; live exclusive references to one place.
(define (exercise [x : (&mut r i64)]) : i64
  (let
    [inner (&mut (deref x))]
    [alias : (&mut r i64) x]
    (set! (deref alias) 7)
    (deref inner)))

(define (main) : i64
  (let
    [value : i64 42]
    (exercise (&mut value))))