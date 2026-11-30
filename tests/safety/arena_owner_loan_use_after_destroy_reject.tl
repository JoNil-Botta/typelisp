;; #9256: a value allocated in a first-class arena, read after the arena is
;; destroyed. The value holds the arena's lender loan, which the destroy ends;
;; the end by brand also invalidated `text`, so the use is reported as before.
(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (let
    [a (arena.make)]
    [text (in-arena a (string.append "a" "b"))]
    (begin
      (arena.destroy-safe! a)
      (string.string-length (& text)))))