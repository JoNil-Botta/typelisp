;; A closure called on the next loop iteration keeps its captured loan live across the write.
(define (main) : i64
  (let
    [n : i64 42]
    [i : i64 0]
    [t : i64 0]
    [r : (& n i64) (& n)]
    [f : (-> i64)
      (lambda () : i64
        (deref r))]
    (while (< i 2)
      (set! t (f))
      (set! n 1)
      (set! i (+ i 1)))
    t))