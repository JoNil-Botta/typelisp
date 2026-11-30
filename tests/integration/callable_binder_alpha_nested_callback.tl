;; #9090: a nested callback type owns its own lifetime on both sides (`b`,
;; `z`), so the function converts, and may call the callback with a local.
(define (main) : i64
  (let
    [h : (-> (& y i64) (-> (& z i64) i64) i64)
      (lambda ([p : (& a i64)] [cb : (-> (& b i64) i64)]) : i64
        (let
          [w : i64 21]
          (+ (cb (& w)) (cb p))))]
    [v : i64 21]
    (h
      (& v)
      (lambda ([q : (& i64)]) : i64
        (deref q)))))