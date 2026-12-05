;; The generated compact vector has a capacity-sized backing and a live prefix.
(import stdlib.vector)
(import (vector.vector i64 core) as values)

(define call-order : i64
  0)

(define (argument [tag : i64] [value : i64]) : i64
  (set! call-order (+ (* call-order 10) tag))
  value)

(define (evaluate-once?) : bool
  (let
    [v (array (values.new))]
    (values.push! (array-ref v (argument 1 0)) (argument 2 7))
    (unless (= call-order 12) (return false))
    (set! call-order 0)
    (values.set! (array-ref v (argument 1 0)) (argument 2 0) (argument 3 42))
    (and (= call-order 123) (= (values.get (& (array-ref v 0)) 0 0) 42))))

(define (main) : i64
  (let
    [v : values.Vec (values.with-capacity 0)]
    [fresh : values.Vec (values.new)]
    (unless (= (values.capacity (& fresh)) 4) (return 1))
    (unless (= (values.len (& fresh)) 0) (return 2))
    (unless (= (values.capacity (& v)) 1) (return 3))
    (unless (= (array-length (values.view (& v))) 0) (return 4))
    (unless (= (array-length (values.view-mut (&mut v))) 0) (return 5))
    (unless (= (values.get (& v) 0 101) 101) (return 6))
    (values.push! v 20)
    (values.push-ref! (&mut v) 37)
    (unless (= (values.len (& v)) 2) (return 7))
    (unless (= (values.capacity (& v)) 2) (return 8))
    (unless (= (values.get (& v) 0 101) 20) (return 9))
    (unless (= (values.get (& v) 1 101) 37) (return 10))
    (values.grow (&mut v))
    (unless (= (array-length (values.slots (& v))) 4) (return 11))
    (unless (= (values.len (& v)) 2) (return 12))
    (let
      [live (values.view (& v))]
      (unless (= (array-length live) 2) (return 13))
      (unless (= (array-ref live 1) 37) (return 14)))
    (values.set! v 0 18)
    (values.set-ref! (&mut v) -1 90)
    (values.set-ref! (&mut v) 2 91)
    (unless (= (values.len (& v)) 2) (return 21))
    (unless (= (values.get (& v) 1 101) 37) (return 22))
    (unless (= (values.get (& v) 0 101) 18) (return 15))
    (unless (= (values.get (& v) -1 101) 101) (return 16))
    (unless (= (values.get (& v) 2 101) 101) (return 17))
    (let
      [live (values.view-mut (&mut v))]
      (unless (= (array-length live) 2) (return 18))
      (set! (array-ref live 1) 24))
    (unless (= (values.get (& v) 1 101) 24) (return 19))
    (unless (evaluate-once?) (return 20))
    (+ (values.get (& v) 0 0) (values.get (& v) 1 0))))