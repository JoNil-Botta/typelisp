;; #10324: the invalidated argument's shape and its formal's are too long to
;; be flat (DAG shapes), and its last field holds a value of the arena the
;; call ends, shortened to the local lifetime of `loc`. The callee reads it
;; after destroying the arena.
(import stdlib.arena)

(defstruct Wide
  (:lifetimes o q1 q2 q3 q4 q5 q6 q7 q8 q9 q10 q11 q12 q13 q14 q15 q16)
  (arena (arena.Arena o))
  (f1 (& q1 i64))
  (f2 (& q2 i64))
  (f3 (& q3 i64))
  (f4 (& q4 i64))
  (f5 (& q5 i64))
  (f6 (& q6 i64))
  (f7 (& q7 i64))
  (f8 (& q8 i64))
  (f9 (& q9 i64))
  (f10 (& q10 i64))
  (f11 (& q11 i64))
  (f12 (& q12 i64))
  (f13 (& q13 i64))
  (f14 (& q14 i64))
  (f15 (& q15 i64))
  (f16 (& q16 i64)))

(define (churn) : i64
  (let
    [ar2 (arena.make)]
    [junk (in-arena ar2 (box (ann 7 : i64)))]
    [junk2 (in-arena ar2 (box (ann 9 : i64)))]
    (+ (deref junk) (deref junk2))))

(define (gw
  [st
    : (Wide r q1 q2 q3 q4 q5 q6 q7 q8 q9 q10 q11 q12 q13 q14 q15 q16)
    (:invalidate r)]) : i64
  (let
    [v : (& q16 i64) st.f16]
    (begin
      (arena.destroy-safe! st.arena)
      (+ (churn) (deref v)))))

(define (main) : i64
  (let
    [ar (arena.make)]
    [cell (in-arena ar (box (ann 42 : i64)))]
    [loc : i64 1]
    [w : (& loc i64) (& (deref cell))]
    (gw
      (Wide
        ar
        (& loc)
        (& loc)
        (& loc)
        (& loc)
        (& loc)
        (& loc)
        (& loc)
        (& loc)
        (& loc)
        (& loc)
        (& loc)
        (& loc)
        (& loc)
        (& loc)
        (& loc)
        w))))