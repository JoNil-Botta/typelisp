;; #9090: as callable_binder_alpha_nested_elided_lambda_reject, through a
;; binding whose annotation elides both lifetimes: one elided spelling there
;; names a binder of each function type.
(define (main) : i64
  (let
    [y : i64 1]
    [h0 : (-> (& i64) (-> (& i64) i64) i64)
      (lambda ([p : (& a i64)] [cb : (-> (& b i64) i64)]) : i64
        (let
          [w : i64 3]
          (cb (& w))))]
    [h : (-> (& y i64) (-> (& y i64) i64) i64) h0]
    0))