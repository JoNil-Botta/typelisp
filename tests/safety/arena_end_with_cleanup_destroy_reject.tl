;; #9256: a `with` cleanup that destroys its binder. The arena `a` holds ends
;; by identity at the scope exit, and `w`, which holds a value of it under a
;; local lifetime, is read after the end.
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
    (begin
      (with ([a ar arena.destroy-safe!]) unit)
      (deref w))))

(define (main) : i64
  (let
    [ar (arena.make)]
    [cell (in-arena ar (box (ann 42 : i64)))]
    (f ar (& (deref cell)))))