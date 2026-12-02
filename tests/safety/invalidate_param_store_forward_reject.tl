;; #9494 reject twin: the forwarded `:invalidate` parameter is the arena, so
;; a reference into it stored beside it under another lifetime would outlive
;; the arena `consume` destroys.
(import stdlib.arena)

(defstruct Store
  (:lifetimes o q)
  (arena (arena.Arena o))
  (val (& q i64)))

(define (consume [st : (Store r q) (:invalidate r)]) : i64
  (let
    [v : (& q i64) st.val]
    (begin
      (arena.destroy-safe! st.arena)
      (deref v))))

(define (wrap [a : (arena.Arena r) (:invalidate r)] [x : (& r i64)]) : i64
  (consume (Store a x)))

(define (main) : i64
  0)