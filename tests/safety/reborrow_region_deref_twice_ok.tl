;; #10447: two call-argument reborrows `(&mut (deref q))` of `q : (&mut r (Pay r))` around a write through `q` are accepted: each reborrow is a fresh region bounded by `r`.
(import stdlib.arena)

(defstruct Holder
  (:lifetimes r)
  (ptr (&mut r i64)))

(defstruct Pay
  (:lifetimes r)
  (n i64)
  (inner (Holder r)))

(defenum Slot
  (:lifetimes r)
  (Some (Pay r))
  (None))

(defstruct Outer
  (:lifetimes r)
  (slot (Slot r)))

(defenum Two
  (:lifetimes r)
  (Both (Pay r) i64)
  (Nope))

(defstruct TOuter
  (:lifetimes r)
  (t (Two r)))

(defstruct Wrap
  (:lifetimes a r)
  (q (& a (Pay r))))

(define (read-pay [q : (& (Pay r))]) : i64
  q.n)

(define (read-pay-mut [q : (&mut (Pay r))]) : i64
  q.n)

(define (read-outer [s : (& (Outer r))]) : i64
  0)

(define (read-touter [s : (& (TOuter r))]) : i64
  0)

(define (id [q : (& a (Pay r))]) : (& a (Pay r))
  q)

(define (read-holder [h : (& (Holder r))]) : i64
  0)

(define (read-holder-mut [h : (&mut (Holder r))]) : i64
  0)

(define (take-pay [q : (Pay r)]) : i64
  0)

(define (read-outer-mut [s : (&mut (Outer r))]) : i64
  0)

(define (write-pay-mut [q : (&mut (Pay r))]) : i64
  (begin
    (set! q.n 9)
    0))

(define (take-mut [q : (&mut (Pay r))]) : i64
  0)

(define (peek-n [q : (&mut (Pay r))]) : (& i64)
  (& q.n))

(define (exercise
  [_owner : (& (arena.Arena r))]
  [om : (&mut r (Outer r))]
  [q : (&mut r (Pay r))]
  [v : (&mut r i64)]
  [c : bool]) : i64
  (begin
    (take-mut (&mut (deref q)))
    (set! (deref q).n 3)
    (take-mut (&mut (deref q)))))

(define (main) : i64
  0)