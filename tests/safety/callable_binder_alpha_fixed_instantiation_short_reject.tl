;; #9090: twin of callable_binder_alpha_fixed_instantiation. Converted to a
;; type fixed to `long`, the function keeps that lifetime: a call cannot
;; choose a shorter one.
(define (ident [p : (& a i64)]) : (& a i64)
  p)

(define (main) : i64
  (let
    [long : i64 1]
    [at-long : (-> (& long i64) (& long i64)) ident]
    (let
      [short : i64 5]
      (at-long (& short)))
    0))