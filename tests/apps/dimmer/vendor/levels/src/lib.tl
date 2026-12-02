;: Scale a cue digit (0 through 9) to the given maximum duty cycle.
(define (duty [level : u8] [maximum : u8]) : i64
  (/ (* (cast level : i64) (cast maximum : i64)) 9))