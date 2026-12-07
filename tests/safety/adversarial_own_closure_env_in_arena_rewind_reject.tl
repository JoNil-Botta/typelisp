;; A closure environment built inside in-arena ends with the phase rewind.
(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (let
    [b : arena.Arena (arena.make)]
    [p : arena.ArenaPhase (arena.phase b)]
    [n : i64 41]
    [f : (-> i64)
      (in-arena
        b
        (lambda () : i64
          (+ n 1)))]
    (arena.rewind-safe! p)
    (let
      [u : String (in-arena b (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ"))]
      [w : String (in-arena b (string.append "abcdefghijklmnop" "qrstuvwxyz"))]
      (f))))