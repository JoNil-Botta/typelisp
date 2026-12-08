(defstruct BoxPair
  (left i64)
  (right i64))

(define (take-box-i64 [b : (Box i64)]) : i64
  (deref b))

(define (take-box-pair [b : (Box BoxPair)]) : i64
  (let
    [p : BoxPair (deref b)]
    (+ p.left p.right)))

(define (accept-unit [_u : unit]) : i64
  5)

(define (test-box-i64) : i64
  (let
    [o : (Box i64) (box 10)]
    [f
      (lambda () : i64
        (take-box-i64 o))]
    (f)))

(define (test-box-struct) : i64
  (let
    [o : (Box BoxPair) (box (BoxPair 7 8))]
    [f
      (lambda () : i64
        (take-box-pair o))]
    (f)))

(define (with-ref-box [r : (& (Box i64))]) : i64
  (let
    [f
      (lambda () : i64
        (deref (deref r)))]
    (f)))

(define (test-ref-box) : i64
  (let
    [o : (Box i64) (box 6)]
    (with-ref-box (& o))))

(define (with-mut-ref-box [r : (&mut (Box i64))]) : i64
  (let
    [f
      (lambda () : i64
        (set! (deref r) (box (+ (deref (deref r)) 3)))
        (deref (deref r)))]
    (f)))

(define (test-mut-ref-box) : i64
  (let
    [o : (Box i64) (box 3)]
    (with-mut-ref-box (&mut o))))

(define (test-unit-capture) : i64
  (let
    [u : unit unit]
    [f
      (lambda () : i64
        (accept-unit u))]
    [g
      (lambda () : unit
        u)]
    (g)
    (f)))

(define (main) : i64
  (+
    (test-box-i64)
    (+
      (test-box-struct)
      (+ (test-ref-box) (+ (test-mut-ref-box) (test-unit-capture))))))