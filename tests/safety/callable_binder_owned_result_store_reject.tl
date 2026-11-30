;; #9098: the result of a call at a lifetime the call chose carries the
;; argument's lifetime, so it cannot be stored in a longer-lived binding.
(define (main) : i64
  (let
    [inner : i64 1]
    [slot : (& inner i64) (& inner)]
    [pick
      (lambda ([q : (& fresh i64)]) : (& fresh i64)
        q)]
    (let
      [later : i64 2]
      (set! slot (pick (& later))))
    (deref slot)))