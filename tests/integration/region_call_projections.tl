(defstruct Pair
  (left i64)
  (right i64))

(define (read-pair [p : (& p Pair)]) : (in p Pair)
  (deref p))

(define (read-tuple [p : (& p (Tuple i64 i64))]) : (in p (Tuple i64 i64))
  (deref p))

(define (read-array [p : (& p (Array i64 2))]) : (in p (Array i64 2))
  (deref p))

(define (make-pair) : Pair
  (Pair 1 42))

(define (make-tuple) : (Tuple i64 i64)
  (tuple 1 42))

(define (make-array-value) : (Array i64 2)
  (array 1 42))

(defstruct Record
  (label String)
  (value i64))

(defstruct Container
  (record Record))

(define (read-record [p : (& p Container)]) : (in p Record)
  p.record)

(defstruct Holder
  (:lifetimes r)
  (item (& r i64)))

(define (read-holder [p : (& p (Holder r))]) : (in p (Holder r))
  (deref p))

(define (main) : i64
  (let
    [p (make-pair)]
    [t (make-tuple)]
    [a (make-array-value)]
    [bound-p (read-pair (& p))]
    [bound-t (read-tuple (& t))]
    [bound-a (read-array (& a))]
    [c (Container (Record "label" 42))]
    [local : i64 42]
    [holder (Holder (& local))]
    (if (and
      (= (read-pair (& p)).right 42)
      (= (tuple-ref (read-tuple (& t)) 1) 42)
      (= (array-ref (read-array (& a)) 1) 42)
      (= bound-p.right 42)
      (= (tuple-ref bound-t 1) 42)
      (= (array-ref bound-a 1) 42)
      (= (make-pair).right 42)
      (= (tuple-ref (make-tuple) 1) 42)
      (= (array-ref (make-array-value) 1) 42)
      (= (read-record (& c)).value 42)
      (= (deref (read-holder (& holder)).item) 42))
      42
      0)))