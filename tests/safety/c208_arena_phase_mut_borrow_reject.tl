;; #10947: a `&mut` borrow of a phase token let a helper store an earlier
;; phase into it, so `rewind-safe!` freed the live value `x`.
(import stdlib.io)
(import stdlib.arena)
(import stdlib.string)

(define (swap-in [dst : (&mut arena.ArenaPhase)] [src : arena.ArenaPhase]) : unit
  (set! (deref dst) src))

(define (main) : i64
  (let
    [a (arena.make)]
    [p1 (arena.phase a)]
    [x : String (in-arena a (string.int->string 1234567))]
    [p2 (arena.phase a)]
    (swap-in (&mut p2) p1)
    (arena.rewind-safe! p2)
    (let
      [y : String (in-arena a (string.int->string 7654321))]
      (io.println "x={} y={}" x y)
      (if (string.eq (& x) "1234567")
        42
        7))))