;; #10324: an `:invalidate` call whose invalidated argument's own field holds
;; a value of the arena the call ends, under the local lifetime `y`. The
;; callee reads `st.val` after destroying `st.arena`.
(import stdlib.arena)

(defstruct Store
  (:lifetimes o q)
  (arena (arena.Arena o))
  (val (& q i64)))

(define (churn) : i64
  (let
    [ar2 (arena.make)]
    [junk (in-arena ar2 (box (ann 7 : i64)))]
    [junk2 (in-arena ar2 (box (ann 9 : i64)))]
    (+ (deref junk) (deref junk2))))

(define (g [st : (Store r q) (:invalidate r)]) : i64
  (let
    [v : (& q i64) st.val]
    (begin
      (arena.destroy-safe! st.arena)
      (+ (churn) (deref v)))))

(define (main) : i64
  (let
    [ar (arena.make)]
    [cell (in-arena ar (box (ann 42 : i64)))]
    [y : i64 1]
    [w : (& y i64) (& (deref cell))]
    (g (Store ar w))))