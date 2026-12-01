;; #10324: a helper forwards its `:invalidate` argument to a callee that
;; returns the field after destroying the arena, and reads the result. The
;; caller's argument holds a value of that arena in the field.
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

(define (g [st : (Store r q) (:invalidate r)]) : (& q i64)
  (let
    [v : (& q i64) st.val]
    (begin
      (arena.destroy-safe! st.arena)
      v)))

(define (f [st : (Store s z) (:invalidate s)]) : i64
  (let
    [res (g st)]
    (+ (churn) (deref res))))

(define (main) : i64
  (let
    [ar (arena.make)]
    [cell (in-arena ar (box (ann 42 : i64)))]
    (f (Store ar (& (deref cell))))))