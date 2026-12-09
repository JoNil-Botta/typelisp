;; #10928 negative control: value allocated in with-arena r inside (in-arena s ...) still cannot escape r.
(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (let
    [s (arena.make)]
    [t (in-arena s (with-arena r (string.int->string 123456789)))]
    (string.string-length (& t))))