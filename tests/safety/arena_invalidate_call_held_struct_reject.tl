;; #9256: an `:invalidate` call whose other argument is a struct holding a
;; value of the arena the call ends, under the local lifetime `y`. The callee
;; reads `b.value` after destroying the arena.
(import stdlib.arena)

(defstruct RefBox
  (:lifetimes m)
  (value (& m i64)))

(define (gb [owner : (arena.Arena r) (:invalidate r)] [b : (RefBox y)]) : i64
  (begin
    (arena.destroy-safe! owner)
    (let
      [ar2 (arena.make)]
      [junk (in-arena ar2 (box (ann 7 : i64)))]
      [junk2 (in-arena ar2 (box (ann 9 : i64)))]
      (+ (deref b.value) (+ (deref junk) (deref junk2))))))

(define (f [ar : (arena.Arena r) (:invalidate r)] [v : (& r i64)]) : i64
  (let
    [y : i64 1]
    [b : (RefBox y) (RefBox v)]
    (gb ar b)))

(define (main) : i64
  (let
    [ar (arena.make)]
    [cell (in-arena ar (box (ann 42 : i64)))]
    (f ar (& (deref cell)))))