;; #9090: as callable_binder_alpha_nested_elided_named_reject, for an imported
;; function.
(import callable_binder_alpha_imported_dep as dep)

(define (main) : i64
  (let
    [y : i64 1]
    [h : (-> (& y i64) (-> (& y i64) i64) i64) dep.callit]
    0))