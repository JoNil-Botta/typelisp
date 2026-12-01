;; #9256: an end through a place. `st.arena` is destroyed, so the arena `st`
;; holds ends by identity, and `w`, which holds a value of it under a local
;; lifetime, is read after the end.
(import stdlib.arena)

(defstruct Holder
  (:lifetimes owner)
  (arena (arena.Arena owner)))

(define (release [owner : (arena.Arena r) (:invalidate r)]) : unit
  (arena.destroy-safe! owner))

(define (f [ar : (arena.Arena r) (:invalidate r)] [v : (& r i64)]) : i64
  (let
    [y : i64 1]
    [w : (& y i64) v]
    [st (Holder ar)]
    (begin
      (arena.destroy-safe! st.arena)
      (deref w))))

(define (main) : i64
  (let
    [ar (arena.make)]
    [cell (in-arena ar (box (ann 42 : i64)))]
    (f ar (& (deref cell)))))