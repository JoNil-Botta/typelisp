;; #10447: a reborrow passed through a function returning it at its own region, dead before a write through `q`, is accepted.
(import stdlib.arena)

(defstruct Holder
  (:lifetimes r)
  (ptr (&mut r i64)))

(defstruct Pay
  (:lifetimes r)
  (n i64)
  (inner (Holder r)))

(defstruct Cell
  (:lifetimes a r)
  (q (&mut a (Pay r))))

(define (take-mut [q : (&mut (Pay r))]) : i64
  0)

(define (keep [x : (&mut s (Pay s))]) : i64
  0)

(define (pass [x : (&mut a (Pay r))]) : (&mut a (Pay r))
  x)

(define (read-cell [c : (& (Cell a r))]) : i64
  0)

(define (g
  [_o : (& (arena.Arena r))]
  [q : (&mut r (Pay r))]
  [hh : (&mut r (Holder r))]
  [v : (&mut r i64)]
  [c : bool]) : i64
  (let
    [k (pass (&mut (deref q)))]
    (begin
      (take-mut k)
      (set! (deref q).n 3)
      0)))

(define (main) : i64
  0)