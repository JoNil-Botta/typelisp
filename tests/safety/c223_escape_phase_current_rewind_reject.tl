;; #10930 adversarial: arena.phase on arena.current inside with-escape must be rejected.
(import stdlib.arena)

(define (main) : i64
  (let
    [s (arena.make)]
    (with-escape
      s
      (let
        [p (arena.phase (arena.current))]
        (arena.rewind-safe! p)
        0))))