;; #10947: safe code cannot construct a phase from an earlier mark of the same
;; arena, which `rewind-safe!` would trust past the live value `x`.
(import stdlib.io)
(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (let
    [a (arena.make)]
    [m : arena.ArenaMark (in-arena a (arena.mark))]
    [x : String (in-arena a (string.int->string 1234567))]
    [p2 (arena.phase a)]
    (set! p2 (arena.ArenaPhase a m))
    (arena.rewind-safe! p2)
    (let
      [y : String (in-arena a (string.int->string 7654321))]
      (io.println "x={} y={}" x y)
      (if (string.eq (& x) "1234567")
        42
        7))))