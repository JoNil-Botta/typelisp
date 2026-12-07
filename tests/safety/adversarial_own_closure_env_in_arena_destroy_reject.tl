;; A closure environment built inside in-arena ends with that arena.
(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (let
    [b (arena.make)]
    [n : i64 41]
    [f : (-> i64)
      (in-arena
        b
        (lambda () : i64
          (+ n 1)))]
    (arena.destroy-safe! b)
    (let
      [u : String (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ")]
      (f))))