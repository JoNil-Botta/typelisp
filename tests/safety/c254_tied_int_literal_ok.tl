;; #8806 D03/D04/F23: integer literals (directly or at the tail of begin/let)
;; preserve the expected region tag when passed to an (in p i64) parameter.
(define (tied [p : (& p i64)] [v : (in p i64)]) : (in p i64)
  v)

(define (direct [p : (& p i64)]) : (in p i64)
  (tied p 1))

(define (in-begin [p : (& p i64)]) : (in p i64)
  (tied
    p
    (begin
      1)))

(define (in-let [p : (& p i64)]) : (in p i64)
  (tied
    p
    (let
      [a 1]
      2)))

(define (main) : i64
  (let
    [x : i64 0]
    [a : i64 (cast (direct (& x)) : i64)]
    [b : i64 (cast (in-begin (& x)) : i64)]
    [c : i64 (cast (in-let (& x)) : i64)]
    (+ a (+ b c))))