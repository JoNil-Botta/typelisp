;; #10274: twin of constructor_unchosen_lifetime_innermost. The lifetime is
;; fixed once for the binding, to `x`, never afresh per use: the mutable field
;; of that lifetime cannot take a callback fixed to the shorter-lived `y`,
;; which a later call with `(& x)` would then run on a dead borrow's lifetime.
(defstruct OpsI
  (:lifetimes a)
  (get (-> (& a i64) (& a i64))))

(define (ident [p : (& v i64)]) : (& v i64)
  p)

(define (main) : i64
  (let
    [x : i64 42]
    [ops (OpsI ident)]
    (let
      [y : i64 1]
      [f : (-> (& y i64) (& y i64)) ident]
      (set! ops.get f))
    (deref (ops.get (& x)))))