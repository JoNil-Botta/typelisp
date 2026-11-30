;; #9090: twin of callable_binder_alpha_named_elided_annotation, storing the
;; result of a call with a short borrow.
(define (ident [p : (& i64)]) : (& i64)
  p)

(define (main) : i64
  (let
    [long : i64 1]
    [slot : (& long i64) (& long)]
    [same : (-> (& i64) (& i64)) ident]
    (let
      [short : i64 5]
      (set! slot (same (& short))))
    (deref slot)))