;; Copies, reborrows, captures and globals are not merged by aliasing assumptions.
(defstruct P
  (x i64)
  (y i64))

(defstruct Q
  (xs (Array i64 2)))

(define g : i64
  0)

(define (bump [p : (&mut i64)]) : unit
  (set! (deref p) (+ (deref p) 1)))

(define (swap [p : (&mut P)]) : unit
  (let
    [t p.x]
    (set! p.x p.y)
    (set! p.y t)))

(define (clobber [a : (Array i64 3)]) : i64
  (set! (array-ref a 0) 100)
  (array-ref a 0))

(define (step) : unit
  (set! g (+ g 3)))

(define (shift-left [v : (&mut (Slice i64))]) : unit
  (let
    [i : i64 0]
    (while (< i (- (length v) 1))
      (set! (array-ref v i) (array-ref v (+ i 1)))
      (set! i (+ i 1)))))

(define (main) : i64
  (let
    [a : (Array i64 4) (array 1 2 3 4)]
    [b a]
    [p (P 1 2)]
    [p2 p]
    [x : i64 5]
    [y x]
    [c : (Array i64 3) (array 1 2 3)]
    [q (Q (array 1 2))]
    [q2 q]
    [t (tuple 1 2)]
    [u t]
    [s : i64 0]
    [i : i64 0]
    [d : (Array i64 5) (array 1 2 3 4 5)]
    (set! (array-ref a 0) 9)
    (set! p.x 9)
    (bump (&mut x))
    (bump (&mut x))
    (swap (&mut p2))
    (set! (array-ref q.xs 1) 9)
    (set! (tuple-ref t 0) 7)
    (let
      [f
        (lambda () : i64
          (array-ref c 1))]
      (set! (array-ref c 1) 50)
      (when (!= (f) 2) (return 1)))
    (while (< i 4)
      (set! s (+ s g))
      (step)
      (set! i (+ i 1)))
    (shift-left (&mut d))
    (cond
      [(!= (array-ref b 0) 1) 2]
      [(!= (array-ref a 0) 9) 3]
      [(!= p2.x 2) 4]
      [(!= p.x 9) 5]
      [(or (!= x 7) (!= y 5)) 6]
      [(or (!= (clobber c) 100) (!= (array-ref c 0) 1)) 7]
      [(!= (array-ref q2.xs 1) 2) 8]
      [(!= (tuple-ref u 0) 1) 9]
      [(!= s 18) 10]
      [(or (!= (array-ref d 0) 2) (!= (array-ref d 4) 5)) 11]
      [else 0])))