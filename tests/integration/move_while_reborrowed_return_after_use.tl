;; #10291 accepted twin: returning the parameter after the reborrow's last
;; use.
(define (exercise [x : (&mut r i64)]) : (&mut r i64)
  (let
    [inner (&mut (deref x))]
    (set! (deref inner) 42)
    x))

(define (wrap [x : (&mut r i64)]) : i64
  (deref (exercise x)))

(define (main) : i64
  (let
    [value : i64 0]
    (wrap (&mut value))))