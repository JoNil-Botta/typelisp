;; #11544: assigning a tracked ordinary owner a helper-made arena would keep its proof.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define (mk) : arena.Arena
  (arena.make-atomic))

(define (main) : i64
  (let
    [s : arena.Arena (arena.make)]
    (begin
      (set! s (mk))
      (with-escape s (string.string-length (string.append "a" "b"))))))