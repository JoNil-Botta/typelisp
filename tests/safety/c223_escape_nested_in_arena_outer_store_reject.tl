;; #10929 adversarial: (in-arena s ...) inside nested (with-escape s (with-escape o ...)) stored to outer binding must be rejected.
(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (let
    [s (arena.make)]
    [o (arena.make)]
    [t (in-arena s (string.append "in" "it"))]
    (with-escape
      s
      (with-escape o (set! t (in-arena s (string.int->string 123456789))) 0))
    (string.string-length (& t))))