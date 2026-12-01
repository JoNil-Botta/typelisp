;; #10291 accepted twin: a shared reborrow read before the move does not
;; outlive it.
(define (exercise [x : (&mut r i64)]) : i64
  (let
    [inner (& (deref x))]
    [seen : i64 (deref inner)]
    [alias x]
    (set! (deref alias) (+ seen 1))
    (deref alias)))

(define (main) : i64
  (let
    [value : i64 41]
    (exercise (&mut value))))