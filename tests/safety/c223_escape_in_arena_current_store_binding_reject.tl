;; #10929 adversarial: (in-arena (arena.current) ...) inside (with-escape s ...) stored to outer binding must be rejected.
(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (let
    [s (arena.make)]
    [t (in-arena s (string.append "in" "it"))]
    (with-escape
      s
      (let
        [c (arena.current)]
        (set! t (in-arena c (string.int->string 123456789)))
        0))
    (string.string-length (& t))))