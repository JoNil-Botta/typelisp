;; #8750: (+= (array-ref G i) d) and let-bound borrows of same-module and
;; imported globals succeed while keeping NLL and local-shadow separation.
(import foreign_global_dep as dep)

(defstruct Pay
  (a i64)
  (links (Array i64 3)))

(define counts : (Array i64 4)
  (array 0 0 0 0))
(define g : Pay
  (Pay 20 (array 1 2 3)))

(define (read-pay [p : (& Pay)]) : i64
  p.a)

(define (in-program-param [program : (& program i64)]) : i64
  (let
    [r (& g)]
    (+ r.a (deref program))))

(define (main) : i64
  (+= (array-ref counts 1) 2)
  (+= (array-ref counts 1) 3)
  (let
    [p (&mut (array-ref counts 2))]
    (set! (deref p) (+ (deref p) 7))
    unit)
  (let
    [sum : i64 0]
    (for [x (& g.links)]
      (+= sum (deref x)))
    (let
      [r (& g)]
      [r2
        (let
          [g : i64 99]
          r)]
      [fc (& dep.counter)]
      [k : i64 4]
      (+
        (array-ref counts 1)
        (+
          (array-ref counts 2)
          (+
            sum
            (+ r.a (+ (read-pay r2) (+ (in-program-param (& k)) (deref fc))))))))))