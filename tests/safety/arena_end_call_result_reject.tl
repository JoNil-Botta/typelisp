;; #9256: an `:invalidate` call whose argument is a call result. The arenas
;; the locals of that argument hold end by identity, and `w`, which holds a
;; value of `ar` under a local lifetime, is read after the end.
(import stdlib.arena)

(define (release [owner : (arena.Arena r) (:invalidate r)]) : unit
  (arena.destroy-safe! owner))

(define (same [owner : (arena.Arena r)]) : (arena.Arena r)
  owner)

(define (f [ar : (arena.Arena r) (:invalidate r)] [v : (& r i64)]) : i64
  (let
    [y : i64 1]
    [w : (& y i64) v]
    (begin
      (release (same ar))
      (deref w))))

(define (main) : i64
  (let
    [ar (arena.make)]
    [cell (in-arena ar (box (ann 42 : i64)))]
    (f ar (& (deref cell)))))