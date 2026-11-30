;; #9097: a let closure typed again for its capture class reports a comptime error in its body once; the place is a dotted field place.
(defstruct Cell
  (value i64))

(define (bump [c : (&mut h Cell)]) : unit
  ((lambda () : unit
      (let
        [put
          (lambda ([n : i64]) : unit
            (begin
              (set! c.value n)
              (set!
                c.value
                (comptime
                  (comptime.comptime-error
                    "closure body evaluated at compile time")))))]
        (put 1)))))

(define (main) : i64
  0)