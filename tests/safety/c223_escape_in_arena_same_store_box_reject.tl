;; #10929: (in-arena s ...) inside (with-escape s ...) stored to an outer Box must be rejected (E0205).
(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (let
    [s (arena.make)]
    [b (in-arena s (box (string.append "in" "it")))]
    (with-escape
      s
      (set! (deref b) (in-arena s (string.int->string 123456789)))
      0)
    (string.string-length (& (deref b)))))