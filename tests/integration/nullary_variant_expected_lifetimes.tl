;; #10275: a nullary variant holds no reference, so the annotation chooses its
;; enum's lifetime, covariant or invariant, called or bare.
(defenum Opt
  (:lifetimes a)
  (None)
  (Some (& a i64)))

(defenum Cell
  (:lifetimes a)
  (Empty)
  (Full (&mut a i64)))

(define (opt-value [o : (Opt x)]) : i64
  (match o
    [(None) 0]
    [(Some r) (deref r)]))

(define (main) : i64
  (let
    [x : i64 10]
    [y : i64 7]
    [called : (Opt x) (None)]
    [bare : (Opt x) None]
    [cell : (Cell y) (Empty)]
    [bare-cell : (Cell y) Empty]
    (set! called (Some (& x)))
    (+
      (+ (opt-value called) (+ (opt-value bare) 25))
      (+
        (match cell
          [(Empty) 0]
          [(Full r) (deref r)])
        (match bare-cell
          [(Empty) 0]
          [(Full r) (deref r)])))))