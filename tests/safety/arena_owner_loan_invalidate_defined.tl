;; #9256 accepted twin: an `:invalidate` parameter's arena. The callee's value
;; is last used before it destroys the arena, and the caller's before the call
;; that ends it.
(import stdlib.arena)
(import stdlib.string)

(define (finish [owner : (arena.Arena r) (:invalidate r)]) : i64
  (let
    [text (in-arena owner (string.append "abc" "de"))]
    [n : i64 (string.string-length (& text))]
    (begin
      (arena.destroy-safe! owner)
      n)))

(define (main) : i64
  (let
    [a (arena.make)]
    [text (in-arena a (string.append "ab" "cd"))]
    [n : i64 (string.string-length (& text))]
    (+ 33 (+ n (finish a)))))