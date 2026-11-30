;; #9090: a callback type nested in a function type owns its elided lifetime
;; apart from the outer one: under an annotation that elides both, for a lambda
;; with named or elided lifetimes and for a named function.
(define (callit [p : (& i64)] [cb : (-> (& i64) i64)]) : i64
  (let
    [w : i64 7]
    (+ (cb (& w)) (cb p))))

(define (main) : i64
  (let
    [named : (-> (& i64) (-> (& i64) i64) i64)
      (lambda ([p : (& a i64)] [cb : (-> (& b i64) i64)]) : i64
        (let
          [w : i64 7]
          (+ (cb (& w)) (cb p))))]
    [elided : (-> (& i64) (-> (& i64) i64) i64)
      (lambda ([p : (& i64)] [cb : (-> (& i64) i64)]) : i64
        (let
          [w : i64 7]
          (+ (cb (& w)) (cb p))))]
    [function : (-> (& i64) (-> (& i64) i64) i64) callit]
    [v : i64 0]
    [read : (-> (& i64) i64)
      (lambda ([q : (& i64)]) : i64
        (deref q))]
    (+ (named (& v) read) (elided (& v) read) (function (& v) read) 21)))