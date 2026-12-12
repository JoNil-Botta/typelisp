;; Comparing Strings retries inference by reference after rolling back the
;; first attempt, including the synthetic binder for the atomic arena.
(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (let
    [owner (arena.make-atomic)]
    [phase (arena.phase owner)]
    (if (=
      (begin
        (arena.rewind-safe! phase)
        (string.append "a" "b"))
      (string.append "a" "b"))
      42
      0)))