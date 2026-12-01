;; #10291: a local reference made by a reborrow is moved the same way: `inner`
;; cannot move while the reborrow `nested` of its referent is live.
(define (exercise [x : (&mut r i64)]) : i64
  (let
    [inner (&mut (deref x))]
    [nested (&mut (deref inner))]
    [alias inner]
    (set! (deref alias) 7)
    (deref nested)))

(define (main) : i64
  (let
    [value : i64 42]
    (exercise (&mut value))))