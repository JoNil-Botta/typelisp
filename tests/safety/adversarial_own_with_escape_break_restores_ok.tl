;; break out of with-escape restores the enclosing allocation target.
(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (let
    [s (arena.make)]
    [i : i64 0]
    (while (< i 1)
      (set! i 1)
      (with-escape s (break) 0))
    (let
      [t : String (string.int->string 123456789)]
      [u : String (in-arena s (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ"))]
      [n : i64 (string.string-length (& u))]
      (arena.destroy-safe! s)
      (let
        [w : String (string.append "abcdefghijklmnop" "qrstuvwxyz")]
        (if (string.eq (& t) "123456789")
          42
          7)))))