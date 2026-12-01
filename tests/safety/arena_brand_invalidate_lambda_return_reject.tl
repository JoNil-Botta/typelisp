;; #9612, #9256: data of a brand the call invalidates may be held under a
;; local's lifetime, but the arena's end is decided by identity, so it cannot
;; be used after the end.
(import stdlib.arena)

(defstruct RefBox
  (:lifetimes m)
  (value (& m i64)))

(define (release [owner : (arena.Arena r) (:invalidate r)]) : unit
  (arena.destroy-safe! owner))

; Must fail: `v`, handed back by a nested lambda under the lifetime of `y`, is read after the end.
(define (f [ar : (arena.Arena r) (:invalidate r)] [v : (& r i64)]) : i64
  (let
    [y : i64 1]
    [w
      ((lambda () : (& y i64)
          v))]
    (begin
      (release ar)
      (deref w))))

(define (main) : i64
  (let
    [ar (arena.make)]
    [cell (in-arena ar (box (ann 42 : i64)))]
    (f ar (& (deref cell)))))