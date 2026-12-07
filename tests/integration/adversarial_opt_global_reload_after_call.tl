;; #7063 red-team control: A global read before and after a call that writes it is loaded again.
(define g : i64
  5)

(define (bump) : unit
  (set! g (+ g 10)))

(define (f) : i64
  (let
    [a : i64 g]
    (bump)
    (let
      [b : i64 g]
      (+ (* a 100) b))))

(define (main) : i64
  (- (f) 500))