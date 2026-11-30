;; #9090: twin of callable_binder_alpha_imported, for an imported function
;; converted to a type fixed to `long`.
(import callable_binder_alpha_imported_dep as dep)

(define (main) : i64
  (let
    [long : i64 1]
    [at-long : (-> (& long i64) (& long i64)) dep.id]
    (let
      [short : i64 5]
      (at-long (& short)))
    0))