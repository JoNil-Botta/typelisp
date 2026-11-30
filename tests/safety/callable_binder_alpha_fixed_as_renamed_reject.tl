;; #9090: as callable_binder_alpha_fixed_as_elided_reject, with a named owned
;; lifetime.
(define (read [p : (& keep i64)]) : i64
  (let
    [get : (-> (& other i64) i64)
      (lambda ([q : (& keep i64)]) : i64
        (deref q))]
    (get p)))

(define (main) : i64
  0)