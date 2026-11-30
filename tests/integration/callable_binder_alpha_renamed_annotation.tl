;; #9090: owned lifetimes compare by place, not by spelling: `x` and `y`, and a
;; named function's `a`, are the same binder of these function types.
(define (read-it [p : (& a i64)]) : i64
  (deref p))

(define (main) : i64
  (let
    [get : (-> (& y i64) i64)
      (lambda ([q : (& x i64)]) : i64
        (deref q))]
    [ident : (-> (& y i64) (& y i64))
      (lambda ([q : (& x i64)]) : (& x i64)
        q)]
    [named : (-> (& b i64) i64) read-it]
    [one : i64 10]
    [two : i64 12]
    [three : i64 20]
    (+ (get (& one)) (deref (ident (& two))) (named (& three)))))