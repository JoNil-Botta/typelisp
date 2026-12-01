;; #9612, #9256: data of a brand the call invalidates may be held under a
;; local's lifetime, but the arena's end is decided by identity, so it cannot
;; be used after the end.
(import stdlib.arena)

(defstruct RefBox
  (:lifetimes m)
  (value (& m i64)))

(define (release [owner : (arena.Arena r) (:invalidate r)]) : unit
  (arena.destroy-safe! owner))

(define (pick [a : (& q i64)] [b : (& q i64)]) : (& q i64)
  a)

; Must fail: `v`, typed by the call with the lifetime of `y`, is read after the end.
(define (f [ar : (arena.Arena r) (:invalidate r)] [v : (& r i64)]) : i64
  (let
    [y : i64 1]
    [w (pick v (& y))]
    (begin
      (release ar)
      (deref w))))

(define (main) : i64
  0)