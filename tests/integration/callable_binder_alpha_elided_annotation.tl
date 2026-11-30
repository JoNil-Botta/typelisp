;; #9090: an elided lambda under an elided function type. Both own their
;; lifetime, so the binding converts by place, and each call chooses it.
(define (main) : i64
  (let
    [get : (-> (& i64) i64)
      (lambda ([q : (& i64)]) : i64
        (deref q))]
    [ident : (-> (& i64) (& i64))
      (lambda ([q : (& i64)]) : (& i64)
        q)]
    [one : i64 20]
    [two : i64 22]
    (+ (get (& one)) (deref (ident (& two))))))