;; #10486 twin: the `box` pattern moved part 0 out, consuming the box; the
;; whole box is used afterwards.
(define (g [y : (&mut t i64)] [z : (&mut t i64)]) : i64
  (let
    [b (box (tuple y z))]
    (match b
      [(box (tuple c _))
        (begin
          (set! (deref c) 5)
          (let
            [b2 b]
            (deref c)))])))

(define (main) : i64
  (let
    [s : i64 0]
    [u : i64 0]
    (g (&mut s) (&mut u))))