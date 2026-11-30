;; #9090: twin of callable_binder_alpha_reversed_order. The callback comes
;; first, and the reference it returns is the short argument's: it cannot be
;; stored into a longer-lived slot.
(define (pick-rev [cb : (-> (& x i64) (& x i64))] [p : (& x i64)]) : (& x i64)
  (cb p))

(define (ident [p : (& a i64)]) : (& a i64)
  p)

(define (main) : i64
  (let
    [long : i64 1]
    [slot : (& long i64) (& long)]
    (let
      [short : i64 5]
      (set! slot (pick-rev ident (& short))))
    (deref slot)))