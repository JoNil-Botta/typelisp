;; #10324 accepted twins of the wide rows: invalidated arguments whose shapes
;; are too long to be flat, with fields that borrow locals or a value of
;; another arena, read after the destroy, and a field typed with the arena's
;; own lifetime, read before it.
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

(defstruct Wide15
  (:lifetimes o q1 q2 q3 q4 q5 q6 q7 q8 q9 q10 q11 q12 q13 q14 q15)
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
  (f15 (& q15 i64)))

(defstruct WideOwn
  (:lifetimes o q1 q2 q3 q4 q5 q6 q7 q8 q9 q10 q11 q12 q13 q14 q15 q16)
  (arena (arena.Arena o))
  (mine (& o i64))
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

(define (gw15
  [st
    : (Wide15 r q1 q2 q3 q4 q5 q6 q7 q8 q9 q10 q11 q12 q13 q14 q15)
    (:invalidate r)]) : i64
  (let
    [v : (& q15 i64) st.f15]
    (begin
      (arena.destroy-safe! st.arena)
      (+ (churn) (deref v)))))

(define (gown
  [st
    : (WideOwn r q1 q2 q3 q4 q5 q6 q7 q8 q9 q10 q11 q12 q13 q14 q15 q16)
    (:invalidate r)]) : i64
  (let
    [n : i64 (deref st.mine)]
    [v : (& q16 i64) st.f16]
    (begin
      (arena.destroy-safe! st.arena)
      (+ n (deref v)))))

(define (main) : i64
  (let
    [a1 (arena.make)]
    [a2 (arena.make)]
    [a3 (arena.make)]
    [other (arena.make)]
    [cell (in-arena other (box (ann 1 : i64)))]
    [mine (in-arena a3 (box (ann 3 : i64)))]
    [loc : i64 2]
    [x : i64
      (gw
        (Wide
          a1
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
          (& (deref cell))))]
    [y : i64
      (gw15
        (Wide15
          a2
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
          (& loc)))]
    [z : i64
      (gown
        (WideOwn
          a3
          (& (deref mine))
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
          (& loc)))]
    (- (+ x y z) 13)))