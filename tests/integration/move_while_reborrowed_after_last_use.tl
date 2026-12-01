;; #10291 accepted twin: the reborrow's last use is before the move, so the
;; parameter moves freely and the moved reference writes its referent.
(define (exercise [x : (&mut r i64)]) : i64
  (let
    [inner (&mut (deref x))]
    [_set : unit (set! (deref inner) 40)]
    [seen : i64 (deref inner)]
    [alias : (&mut r i64) x]
    (set! (deref alias) (+ seen 2))
    (deref alias)))

(define (main) : i64
  (let
    [value : i64 0]
    (exercise (&mut value))))