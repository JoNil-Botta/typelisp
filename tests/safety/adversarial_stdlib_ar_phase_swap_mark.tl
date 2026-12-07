;; #7063 adversarial stdlib: a phase token given another arena's mark traps at rewind.
(import stdlib.io)
(import stdlib.arena)
(import stdlib.string)

(extern (tl_arena_poison_enable) : unit)

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [a (arena.make)]
    [p (arena.phase a)]
    [s : String (string.int->string 1234567)]
    (set! p.mark (arena.mark))
    (arena.rewind-safe! p)
    (io.println "s={}" s)
    (if (string.eq (& s) "1234567")
      42
      7)))