;; A field store into a register-resident local whose path stays inside the
;; local's own words is lowered as a value update: the field is inserted into
;; the packed word with shift/mask and the rebuilt value is assigned back. Each
;; case checks that the stored field reads back with its own sign/zero
;; extension and that every neighbouring field keeps its bits.
(defstruct Narrow
  (a i8)
  (b u16)
  (c i32))

(defstruct Mixed
  (lo i64)
  (s i16)
  (t u8)
  (flag bool)
  (w i32))

(defstruct Floats
  (x f32)
  (y f32)
  (z f64))

(defstruct Inner
  (u i16)
  (v i16))

(defstruct Outer
  (inner Inner)
  (k i32))

(defstruct Arena
  (count i64)
  (root i64))

;; Bumps the arena through a `&mut` call borrow and returns the new slot: the
;; store of its result must keep the count the call wrote back.
(define (arena-alloc [arena : (&mut arena Arena)] [base : i64]) : i64
  (set! arena.count (+ arena.count 1))
  (+ base arena.count))

(define (narrow-ok [v : i8] [w : u16]) : bool
  (let
    [n : Narrow (Narrow 1 2 3)]
    (set! n.a v)
    (set! n.b w)
    (and (= n.a v) (= n.b w) (= n.c 3))))

(define (mixed-ok [s : i16] [w : i32]) : bool
  (let
    [m : Mixed (Mixed -1 7 200 false -9)]
    (set! m.s s)
    (set! m.flag true)
    (set! m.w w)
    (and (= m.lo -1) (= m.s s) (= m.t (cast 200 : u8)) m.flag (= m.w w))))

(define (floats-ok [y : f32] [z : f64]) : bool
  (let
    [f : Floats (Floats 1.5 2.5 3.5)]
    (set! f.y y)
    (set! f.z z)
    (and (= f.x (cast 1.5 : f32)) (= f.y y) (= f.z z))))

(define (outer-ok [v : i16]) : bool
  (let
    [o : Outer (Outer (Inner -3 4) 5)]
    (set! o.inner.v v)
    (and (= o.inner.u -3) (= o.inner.v v) (= o.k 5))))

(define (arena-ok) : bool
  (let
    [st : Arena (Arena 0 0)]
    (set! st.root (arena-alloc (&mut st) 100))
    (set! st.root (arena-alloc (&mut st) st.root))
    (and (= st.count 2) (= st.root 103))))

;; The stored value writes a neighbouring field through a raw address it takes
;; of the root: the update reads the root after the value, so the write stays.
(define (raw-address-ok) : bool
  (let
    [c : Arena (Arena 1 2)]
    (set!
      c.count
      (begin
        (unsafe
          (ptr-write! (ptr-addr-of c.root) 99))
        7))
    (and (= c.count 7) (= c.root 99))))

(define (loop-sum [n : i64]) : i64
  (let
    [m : Mixed (Mixed 0 0 0 false 0)]
    [i : i64 0]
    (while (< i n)
      (set! m.lo (+ m.lo i))
      (set! m.s (cast i : i16))
      (set! i (+ i 1)))
    (+ m.lo (cast m.s : i64))))

(define (main) : i64
  (if (and
    (narrow-ok -5 65535)
    (narrow-ok 127 0)
    (mixed-ok -2 -2147483648)
    (mixed-ok 32767 2147483647)
    (floats-ok (cast -0.25 : f32) -7.0)
    (outer-ok -1)
    (outer-ok 32767)
    (arena-ok)
    (raw-address-ok)
    (= (loop-sum 10) 54))
    42
    1))