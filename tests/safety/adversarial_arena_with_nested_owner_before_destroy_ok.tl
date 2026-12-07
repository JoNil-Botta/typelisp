;; An inner with owner of an arena finishes its cleanup before an outer with destroys that arena.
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
      ([a s arena.destroy-safe!])
      (with ([x (in-arena a (string.int->string 123456789)) check]) 0))
    (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ")
    seen))