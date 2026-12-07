;; Rewinding a phase after the with scope ended is accepted and the cleanup saw live data.
(import stdlib.arena)
(import stdlib.string)

(extern (tl_arena_poison_enable) : unit)

(define seen : i64
  0)

(define (check [v : String]) : unit
  (set!
    seen
    (if (string.eq (& v) "123456789")
      42
      (string.string-length (& v)))))

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [s (arena.make)]
    [p (arena.phase s)]
    (with ([x (in-arena s (string.int->string 123456789)) check]) 0)
    (arena.rewind-safe! p)
    (in-arena s (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ"))
    seen))