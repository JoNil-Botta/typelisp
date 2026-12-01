;; #9256 accepted twin: an arena made and destroyed on every iteration. Each
;; iteration's values are last used before that iteration's destroy, so the
;; next iteration makes the arena again with no value of the earlier one live.
(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (let
    [total : i64 0]
    [i : i64 0]
    (begin
      (while (< i 6)
        (let
          [a (arena.make)]
          [text (in-arena a (string.append "abc" "defg"))]
          (begin
            (set! total (+ total (string.string-length (& text))))
            (set! i (+ i 1))
            (arena.destroy-safe! a))))
      total)))