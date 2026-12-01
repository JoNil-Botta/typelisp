;; #10291 accepted twin: assigning the parameter to another reference binder
;; after the reborrow's last use, on one path of an `if`.
(define (exercise [c : bool] [x : (&mut r i64)] [y : (&mut r i64)]) : i64
  (let
    [inner (&mut (deref x))]
    [_set : unit (set! (deref inner) 41)]
    [alias
      (if c
        x
        y)]
    (set! (deref alias) (+ (deref alias) 1))
    (deref alias)))

(define (main) : i64
  (let
    [first : i64 0]
    [second : i64 0]
    (exercise true (&mut first) (&mut second))))