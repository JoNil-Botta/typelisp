;; #10280: twin of constructor_formal_spelled_like_binding. A callback fixed to
;; the shorter-lived `b` does not satisfy the invariant lifetime `a` the
;; annotation names, however the formal is spelled.
(defstruct OpsR
  (:lifetimes a)
  (get (-> (& a i64) (& a i64))))

(define (ident [p : (& v i64)]) : (& v i64)
  p)

(define (main) : i64
  (let
    [a : i64 3]
    [b : i64 4]
    [f : (-> (& b i64) (& b i64)) ident]
    [o : (OpsR a) (OpsR f)]
    (deref (o.get (& a)))))