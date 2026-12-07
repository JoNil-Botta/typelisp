;; A reference returned by a closure keeps the captured loan live across a write.
(define (main) : i64
  (let
    [n : i64 42]
    [r : (& n i64) (& n)]
    [f : (-> (& n i64))
      (lambda () : (& n i64)
        r)]
    [out : (& n i64) (f)]
    (set! n 1)
    (deref out)))