;; #9256: an `:invalidate` call whose other argument's formal names the
;; arena's lifetime and another one. The value's second field holds the arena
;; under the local lifetime `y`, and the callee reads it after the destroy.
(import stdlib.arena)

(defstruct Pair
  (:lifetimes a b)
  (first (& a i64))
  (second (& b i64)))

(define (gp [owner : (arena.Arena r) (:invalidate r)] [p : (Pair r y)]) : i64
  (let
    [s : (& y i64) p.second]
    (begin
      (arena.destroy-safe! owner)
      (let
        [ar2 (arena.make)]
        [junk (in-arena ar2 (box (ann 7 : i64)))]
        [junk2 (in-arena ar2 (box (ann 9 : i64)))]
        (+ (deref s) (+ (deref junk) (deref junk2)))))))

(define (f [ar : (arena.Arena r) (:invalidate r)] [v : (& r i64)]) : i64
  (let
    [y : i64 1]
    [w : (& y i64) v]
    [p : (Pair r y) (Pair v w)]
    (gp ar p)))

(define (main) : i64
  (let
    [ar (arena.make)]
    [cell (in-arena ar (box (ann 42 : i64)))]
    (f ar (& (deref cell)))))