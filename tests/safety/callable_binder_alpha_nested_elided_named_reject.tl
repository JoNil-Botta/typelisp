;; #9090: as callable_binder_alpha_nested_elided_lambda_reject, for a named
;; function: its callback parameter's elided lifetime is not `p`'s.
(define (callit [p : (& i64)] [cb : (-> (& i64) i64)]) : i64
  (let
    [w : i64 3]
    (cb (& w))))

(define (main) : i64
  (let
    [y : i64 1]
    [h : (-> (& y i64) (-> (& y i64) i64) i64) callit]
    0))