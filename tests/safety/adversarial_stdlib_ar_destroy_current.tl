;; #7063 adversarial stdlib: destroy-safe! of the current arena (not a local owner) is rejected.
(import stdlib.io)
(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (let
    [s : String (string.int->string 1234567)]
    (arena.destroy-safe! (arena.current))
    (io.println "s={}" s)
    42))