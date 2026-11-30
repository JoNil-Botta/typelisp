;; #9090: a universal function argument instantiates a callee's lifetime by
;; place whatever the argument order. Each pair of callees takes the same
;; callback and reference; only their order differs, and every call is
;; accepted, directly, through a function value and in a constructor.
(defstruct Slot
  (:lifetimes k)
  (v (& k i64)))

(defstruct Pair
  (:lifetimes k)
  (cb (-> (& k i64) i64))
  (p (& k i64)))

(define (use-fixed [p : (& x i64)] [cb : (-> (& x i64) i64)]) : i64
  (cb p))

(define (use-fixed-rev [cb : (-> (& x i64) i64)] [p : (& x i64)]) : i64
  (cb p))

(define (pick-rev [cb : (-> (& x i64) (& x i64))] [p : (& x i64)]) : (& x i64)
  (cb p))

(define (put-rev
  [cb : (-> (&mut m (Slot k)) (& k i64) unit)]
  [slot : (&mut m (Slot k))]
  [v : (& k i64)]) : unit
  (cb slot v))

(define (read-it [p : (& a i64)]) : i64
  (deref p))

(define (ident [p : (& a i64)]) : (& a i64)
  p)

(define (store-it [_s : (&mut q (Slot a))] [v : (& a i64)]) : unit
  (set! _s.v v))

(define (main) : i64
  (let
    [y : i64 4]
    [z : i64 5]
    [w : i64 6]
    [u : i64 7]
    [t : i64 9]
    [s : i64 11]
    [held : (Slot u) (Slot (& u))]
    [via use-fixed-rev]
    [pair (Pair read-it (& s))]
    (put-rev store-it (&mut held) (& u))
    (+
      (+ (use-fixed (& y) read-it) (use-fixed-rev read-it (& z)))
      (+
        (+ (deref (pick-rev ident (& w))) (deref held.v))
        (+ (via read-it (& t)) (pair.cb pair.p))))))