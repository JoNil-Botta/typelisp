;; #10923: nested with-escape on the same arena clones out cleanly without freeing the inner result.
(import stdlib.arena)
(import stdlib.string)

(extern (tl_arena_poison_enable) : unit)

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [s (arena.make)]
    [t : String
      (with-escape
        s
        (let
          [inner : String (with-escape s (string.int->string 123456789))]
          [junk : String (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ")]
          (if (> (string.string-length (& junk)) 0)
            inner
            "bad")))]
    [u : String (in-arena s (string.append "abcdefghijklmnop" "qrstuvwxyz"))]
    (if (and
      (string.eq (& t) "123456789")
      (string.eq (& u) "abcdefghijklmnopqrstuvwxyz"))
      42
      (string.string-length (& t)))))