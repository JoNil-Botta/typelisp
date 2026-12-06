;; #10788 control (#9767 shape): a call result whose declared type names a
;; region keeps it; reading a field is fine, passing it by value is not.
(defstruct Triple
  (a i64)
  (b i64)
  (c i64))

(define (read [p : (& p Triple)]) : (in p Triple)
  (deref p))

(define (use [t : Triple]) : i64
  t.c)

(define (f [p : (& p Triple)]) : i64
  (+ (read p).c (use (read p))))

(define (main) : i64
  (let
    [t : Triple (Triple 1 2 39)]
    (f (& t))))