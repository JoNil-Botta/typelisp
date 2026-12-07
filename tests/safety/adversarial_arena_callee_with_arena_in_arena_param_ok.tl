;; A callee's with-arena over the default arena does not rewind the parameter arena it allocates into.
(import stdlib.arena)
(import stdlib.string)

(extern (tl_arena_poison_enable) : unit)

(define (build [level : (& (arena.Arena owner))]) : (in owner String)
  (with-arena q (in-arena level (string.int->string 123456789))))

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [s (arena.make)]
    [t (build (& s))]
    (in-arena s (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ"))
    (if (string.eq (& t) "123456789")
      42
      (string.string-length (& t)))))