;; An in-arena allocation may leave an enclosing with-arena.
(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (let
    [a (arena.make)]
    [t (with-arena r (in-arena a (string.int->string 12345)))]
    [u : String (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ")]
    (string.string-length (& t))))