;: SPEC borrow contract: a borrow stored into outer boxed storage from a loop
;: body is conservatively live across loop iterations.
(define (read-cell [cell : (Box (& n i64))]) : i64
  1)

(define (main [n : i64] [limit : i64]) : i64
  (let
    [cell : (Box (& n i64)) (box (& n))]
    [i : i64 0]
    (begin
      (while (< i limit)
        (begin
          (set! (deref cell) (& n))
          (set! n 2)
          (set! i (+ i 1))))
      (read-cell cell))))