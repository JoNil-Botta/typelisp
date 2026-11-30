;; #9098: a lambda returning its own argument beside an enclosing lifetime.
(define (pick [_p : (& s i64)] [long : (& keep i64)]) : (& keep i64)
  ((lambda ([q : (& i64)]) : (& i64)
      q)
    long))

(define (main) : i64
  (let
    [long : i64 42]
    [short : i64 7]
    (deref (pick (& short) (& long)))))