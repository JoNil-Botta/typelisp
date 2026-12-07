;; destroy-safe! through a field must not end the active in-arena target.
(import stdlib.arena)
(import stdlib.string)

(defstruct State
  (:lifetimes r)
  (arena (arena.Arena r)))

(define (main) : i64
  (let
    [a (arena.make)]
    [st (State a)]
    (in-arena
      st.arena
      (arena.destroy-safe! st.arena)
      (string.string-length (& (string.int->string 123456789))))))