;; #9090: the reverse conversion. A lambda fixed to the enclosing `keep` does
;; not stand for every choice of an elided lifetime the binding's type owns.
(define (read [p : (& keep i64)]) : i64
  (let
    [get : (-> (& i64) i64)
      (lambda ([q : (& keep i64)]) : i64
        (deref q))]
    (get p)))

(define (main) : i64
  0)