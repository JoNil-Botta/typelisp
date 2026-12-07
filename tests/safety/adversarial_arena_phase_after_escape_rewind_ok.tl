;; A phase taken after a with-escape rewinds only its own allocations.
(import stdlib.arena)
(import stdlib.string)

(extern (tl_arena_poison_enable) : unit)

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [s (arena.make)]
    [k (in-arena s (string.int->string 123456789))]
    [n : i64 (with-escape s (string.string-length (string.append "x" "y")))]
    [p (arena.phase s)]
    [tmp (in-arena s (string.append "tmp" "tmp"))]
    (arena.rewind-safe! p)
    (let
      [u (in-arena s (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ"))]
      (if (string.eq (& k) "123456789")
        (+ 40 n)
        7))))