;; A later with binding whose cleanup destroys the arena would run before an earlier owner's cleanup reads it.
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
    (with
      ([x (in-arena s (string.int->string 123456789)) check]
        [a s arena.destroy-safe!])
      0)
    (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ")
    seen))