;; A match on a re-borrow `(& r)` of a reference `r` reads the enum through
;; `r` (#11433). A register-resident (Copy) enum used to be read from the
;; reference's own words: opt 0 took the `_` arm and opt 2 failed to
;; allocate. Covers `&` and `&mut` references, a let-bound reference, a
;; reference field, a non-tail match, and the memory-class siblings (a
;; non-Copy payload, a struct payload, nested patterns).
(defenum V
  (Var i64)
  (Bool bool)
  (Unit))

(defenum N
  (Num (Box i64))
  (Flag bool)
  (Nil))

(defstruct P
  (x i64)
  (y i64))

(defenum S
  (Pt P)
  (One i64)
  (Zero))

(defenum W
  (Inner V)
  (Leaf i64))

(defstruct H
  (v (& program V)))

(define (shared [c : (& V)]) : i64
  (match (& c)
    [(Bool b)
      (if b
        1
        2)]
    [(Var id) (+ 100 id)]
    [_ 0]))

(define (mutable [c : (&mut V)]) : i64
  (match (& c)
    [(Bool b)
      (if b
        1
        2)]
    [(Var id) (+ 100 id)]
    [_ 0]))

(define (let-bound [c : (& a V)]) : i64
  (let
    [r : (& a V) c]
    (match (& r)
      [(Var id) (+ 0 id)]
      [_ 0])))

(define (field [h : (& H)]) : i64
  (match (& h.v)
    [(Bool b)
      (if b
        1
        2)]
    [(Var id) (+ 100 id)]
    [_ 0]))

(define (non-tail [c : (& V)]) : i64
  (+
    1000
    (match (& c)
      [(Bool b)
        (if b
          1
          2)]
      [(Var id) (+ 100 id)]
      [_ 0])))

(define (boxed [c : (& N)]) : i64
  (match (& c)
    [(Flag b)
      (if b
        1
        2)]
    [(Num n) (+ 100 (deref n))]
    [_ 0]))

(define (point [c : (& S)]) : i64
  (match (& c)
    [(Pt p) (+ p.x p.y)]
    [(One i) i]
    [_ 0]))

(define (nested [c : (& W)]) : i64
  (match (& c)
    [(Inner (Var i)) i]
    [(Inner (Bool b))
      (if b
        1
        2)]
    [(Inner _) 3]
    [(Leaf l) l]))

(define (mint [v : (& h V)]) : (& program V)
  (unsafe
    (ptr-read (ptr-cast (ptr-addr-of v) : (Ptr (& program V))))))

(define (check [got : i64] [want : i64] [bit : i64]) : i64
  (if (= got want)
    0
    bit))

(define (main) : i64
  (let
    [m : V (Var 9)]
    [five : V (Var 5)]
    [h : H (H (mint (& five)))]
    (+
      42
      (check (shared (& (Var 7))) 107 1)
      (check (shared (& (Bool true))) 1 2)
      (check (shared (& (Unit))) 0 4)
      (check (mutable (&mut m)) 109 8)
      (check (let-bound (& (Var 4))) 4 16)
      (check (field (& h)) 105 32)
      (check (non-tail (& (Bool false))) 1002 64)
      (check (boxed (& (Num (box 3)))) 103 128)
      (check (point (& (Pt (P 3 4)))) 7 256)
      (check (nested (& (Inner (Var 11)))) 11 512))))