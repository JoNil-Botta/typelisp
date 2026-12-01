;; #10291 accepted twin: a local reborrow moves once its own reborrow is dead.
(define (exercise [x : (&mut r i64)]) : i64
  (let
    [inner (&mut (deref x))]
    [nested (&mut (deref inner))]
    [_set : unit (set! (deref nested) 40)]
    [alias inner]
    (set! (deref alias) (+ (deref alias) 2))
    (deref alias)))

(define (main) : i64
  (let
    [value : i64 0]
    (exercise (&mut value))))