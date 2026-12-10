;; #10947: overwriting a phase's mark with an earlier mark of the same arena
;; made `rewind-safe!` free `x`, which the checker still treats as live.
(import stdlib.io)
(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (let
    [a (arena.make)]
    [p1 (arena.phase a)]
    [x : String (in-arena a (string.int->string 1234567))]
    [p2 (arena.phase a)]
    (set! p2.mark p1.mark)
    (arena.rewind-safe! p2)
    (let
      [y : String (in-arena a (string.int->string 7654321))]
      (io.println "x={} y={}" x y)
      (if (string.eq (& x) "1234567")
        42
        7))))