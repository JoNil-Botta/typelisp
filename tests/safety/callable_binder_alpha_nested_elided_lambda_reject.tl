;; #9090: as callable_binder_alpha_nested_fixed_callback_reject, with elided
;; lifetimes. The callback's elided lifetime is its own, not the outer one, so
;; choosing the outer one as `y` must not fix the callback to `y`.
(define (main) : i64
  (let
    [y : i64 1]
    [h : (-> (& y i64) (-> (& y i64) i64) i64)
      (lambda ([p : (& i64)] [cb : (-> (& i64) i64)]) : i64
        (let
          [w : i64 3]
          (cb (& w))))]
    0))