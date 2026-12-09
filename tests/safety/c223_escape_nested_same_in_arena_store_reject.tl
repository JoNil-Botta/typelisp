;; #10929 adversarial: (in-arena s ...) inside nested (with-escape s (with-escape s ...)) stored to outer escape local must be rejected.
(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (let
    [s (arena.make)]
    (with-escape
      s
      (let
        [inner-t (string.append "in" "it")]
        (with-escape
          s
          (set! inner-t (in-arena s (string.int->string 123456789)))
          0)
        (string.string-length (& inner-t))))))