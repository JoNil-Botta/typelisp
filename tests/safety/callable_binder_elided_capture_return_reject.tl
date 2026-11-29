;; #9098: a lambda's elided input lifetime is its own, not the enclosing
;; signature's elided lifetime: it cannot return the captured `p` as its
;; parameter's lifetime.
(define (pick [p : (& i64)] [long : (& keep i64)]) : (& keep i64)
  ((lambda ([q : (& i64)]) : (& i64)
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