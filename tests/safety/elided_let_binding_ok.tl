;; #8853: let can bind &/&mut references carrying elided signature lifetimes,
;; including field/element projections, nominal views, single-input elided
;; returns, and higher-order calls with their own elided parameter lifetimes.
(defstruct Pay
  (a i64)
  (n i64))

(defstruct View
  (:lifetimes a)
  (r (& a i64)))

(define (field-a [p : (& Pay)]) : i64
  p.a)

(define (read-field [p : (& Pay)]) : i64
  (let
    [x p]
    x.a))

(define (pass-on [p : (& Pay)]) : i64
  (let
    [x p]
    (field-a x)))

(define (elem [items : (& (Array Pay 4))] [i : i64]) : i64
  (let
    [x (& (array-ref items i))]
    x.a))

(define (mut-inc [p : (&mut Pay)]) : i64
  (let
    [x p]
    (set! x.a (+ x.a 1))
    x.a))

(define (ret-field [p : (& Pay)]) : (& i64)
  (let
    [x (& p.a)]
    x))

(define (wrap-view [p : (& i64)]) : i64
  (let
    [v (View p)]
    (deref v.r)))

(define (read-i64 [x : (& i64)]) : i64
  (deref x))

(define (invoke-cb [p : (& i64)] [cb : (-> (& i64) i64)]) : i64
  (cb p))

(define (hof-elided [p : (& i64)]) : i64
  (let
    [f : (-> (& i64) i64) read-i64]
    [local : i64 10]
    (+ (invoke-cb p f) (f (& local)))))

(define (main) : i64
  (let
    [p : Pay (Pay 10 2)]
    [arr : (Array Pay 4) (array (Pay 1 0) (Pay 2 0) (Pay 3 0) (Pay 4 0))]
    [k : i64 5]
    (+
      (read-field (& p))
      (+
        (pass-on (& p))
        (+
          (elem (& arr) 2)
          (+
            (mut-inc (&mut p))
            (+
              (deref (ret-field (& p)))
              (+ (wrap-view (& k)) (hof-elided (& k))))))))))