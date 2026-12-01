;; #10291: the returned reborrow is live in the caller, so the parameter
;; cannot be moved into `alias` and written before the return.
(define (exercise [x : (&mut r i64)]) : (&mut r i64)
  (let
    [inner : (&mut r i64) (&mut (deref x))]
    [alias : (&mut r i64) x]
    (set! (deref alias) 1)
    inner))

(define (main) : i64
  0)