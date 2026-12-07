;; A generated option over a mixed-width tuple keeps each slot's sign and width.
(import stdlib.option)
(import (option.option (Tuple i8 i64 u8)) as ot)

(define (main) : i64
  (match (ot.some (tuple (cast -1 : i8) 10 (cast 255 : u8)))
    [(Some (tuple a b c)) (+ (+ (cast a : i64) b) (- (cast c : i64) 252))]
    [None 0]))