;; #10324 accepted twins: an `:invalidate` argument's own fields that hold
;; no value of the arena the call ends. A field of another arena, a field
;; borrowing a local, and the same through a forwarding helper may be read
;; after the destroy; a field typed with the arena's own lifetime holds a
;; value of the arena and is read before it.
(import stdlib.arena)

(defstruct Store
  (:lifetimes o q)
  (arena (arena.Arena o))
  (val (& q i64)))

(defstruct OwnStore
  (:lifetimes o)
  (arena (arena.Arena o))
  (val (& o i64)))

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

(define (g-ret [st : (Store r q) (:invalidate r)]) : (& q i64)
  (let
    [v : (& q i64) st.val]
    (begin
      (arena.destroy-safe! st.arena)
      v)))

(define (f [st : (Store s z) (:invalidate s)]) : i64
  (let
    [res (g-ret st)]
    (+ (churn) (deref res))))

(define (own [st : (OwnStore r) (:invalidate r)]) : i64
  (let
    [n : i64 (deref st.val)]
    (begin
      (arena.destroy-safe! st.arena)
      n)))

(define (main) : i64
  (let
    [a1 (arena.make)]
    [a2 (arena.make)]
    [a3 (arena.make)]
    [a4 (arena.make)]
    [b1 (arena.make)]
    [b2 (arena.make)]
    [cell (in-arena b1 (box (ann 1 : i64)))]
    [cell2 (in-arena b2 (box (ann 4 : i64)))]
    [local : i64 2]
    [mine (in-arena a3 (box (ann 3 : i64)))]
    [x : i64 (g (Store a1 (& (deref cell))))]
    [y : i64 (g (Store a2 (& local)))]
    [z : i64 (f (Store a4 (& (deref cell2))))]
    [w : i64 (own (OwnStore a3 (& (deref mine))))]
    (- (+ x y z w) 32)))