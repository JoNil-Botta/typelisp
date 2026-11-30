;; #9098: a call through a function value does not choose a lifetime that names
;; the enclosing scope. Choosing `s` as `keep` would return the captured `p`
;; under a longer lifetime.
(define (pick [p : (& s i64)] [long : (& keep i64)]) : (& keep i64)
  ((lambda ([q : (& s i64)]) : (& s i64)
      p)
    long))

(define (main) : i64
  (let
    [long : i64 42]
    [got : (& long i64)
      (let
        [short : i64 7]
        (pick (& short) (& long)))]
    (deref got)))