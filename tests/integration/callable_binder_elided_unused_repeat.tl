;; #9098: as callable_binder_elided_repeat, ignoring the argument.
(define hits : i64
  0)

(define (main) : i64
  (let
    [get
      (lambda ([_q : (& i64)]) : unit
        (set! hits (+ hits 1)))]
    [one : i64 1]
    [two : i64 2]
    (get (& one))
    (get (& two))
    (+ hits 40)))