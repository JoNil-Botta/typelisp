;; #10280: twin of constructor_formal_spelled_like_binding. The annotation fixes
;; the struct lifetime to the binding `a`, so a shorter borrow cannot go through
;; the field, nor be stored in a field of the same lifetime.
(defstruct OpsR
  (:lifetimes a)
  (get (-> (& a i64) (& a i64)))
  (slot (& a i64)))

(define (ident [p : (& v i64)]) : (& v i64)
  p)

(define (main) : i64
  (let
    [a : i64 3]
    [o : (OpsR a) (OpsR ident (& a))]
    (let
      [b : i64 4]
      (set! o.slot (o.get (& b))))
    (deref o.slot)))