;; #7063 adversarial stdlib: a poisoned arena phase rewind after the phase values are dead.
(import stdlib.io)
(import stdlib.arena)
(import stdlib.string)

(extern (tl_arena_poison_enable) : unit)

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [a (arena.make)]
    [p (arena.phase a)]
    [v : i64 (string.string-length (& (in-arena a (string.int->string 4242))))]
    (arena.rewind-safe! p)
    (io.println "v={}" v)
    (+ v 38)))