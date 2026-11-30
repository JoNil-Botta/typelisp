;; #9090: a named function's elided lifetime under an elided function type.
(define (read-it [p : (& i64)]) : i64
  (deref p))

(define (ident [p : (& i64)]) : (& i64)
  p)

(define (main) : i64
  (let
    [get : (-> (& i64) i64) read-it]
    [same : (-> (& i64) (& i64)) ident]
    [one : i64 20]
    [two : i64 22]
    (+ (get (& one)) (deref (same (& two))))))