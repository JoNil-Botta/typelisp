;; #9256 accepted twin: the reference and the struct passed beside the
;; `:invalidate` argument hold a value of another arena, which the call does
;; not end, so the callee may read them after it destroys its own.
(import stdlib.arena)

(defstruct RefBox
  (:lifetimes m)
  (value (& m i64)))

(define (g [owner : (arena.Arena r) (:invalidate r)] [w : (& y i64)]) : i64
  (begin
    (arena.destroy-safe! owner)
    (let
      [ar2 (arena.make)]
      [junk (in-arena ar2 (box (ann 7 : i64)))]
      [junk2 (in-arena ar2 (box (ann 9 : i64)))]
      (+ (deref w) (+ (deref junk) (deref junk2))))))

(define (gb [owner : (arena.Arena r) (:invalidate r)] [b : (RefBox y)]) : i64
  (begin
    (arena.destroy-safe! owner)
    (deref b.value)))

(define (main) : i64
  (let
    [ar (arena.make)]
    [br (arena.make)]
    [other (arena.make)]
    [cell (in-arena other (box (ann 13 : i64)))]
    [y : i64 1]
    [w : (& y i64) (& (deref cell))]
    [b : (RefBox y) (RefBox w)]
    (+ (g ar w) (gb br b))))