;; #10930: arena.rewind-safe! on outer with-escape target inside nested with-escape must be rejected (E0212).
(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (let
    [s (arena.make)]
    [o (arena.make)]
    [p (arena.phase s)]
    (with-escape s (with-escape o (arena.rewind-safe! p) 0))))