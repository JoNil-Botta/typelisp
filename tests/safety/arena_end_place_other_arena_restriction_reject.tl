;; #9256: a restriction. The program is sound: `text` is allocated in `second`,
;; which is not destroyed. An end through a place ends every arena its root
;; binding holds, so the destroy of `st.a` also ends `second`.
(import stdlib.arena)
(import stdlib.string)

(defstruct Two
  (:lifetimes x y)
  (a (arena.Arena x))
  (b (arena.Arena y)))

(define (main) : i64
  (let
    [first (arena.make)]
    [second (arena.make)]
    [text (in-arena second (string.append "a" "b"))]
    [st (Two first second)]
    (begin
      (arena.destroy-safe! st.a)
      (+ 40 (string.string-length (& text))))))