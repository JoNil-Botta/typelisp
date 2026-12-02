;; #10280: a call-site lifetime spelled like the struct's own formal `a` names
;; the binding `a`; the annotation chooses the formal by position, as it does
;; for any other spelling.
(defstruct OpsR
  (:lifetimes a)
  (get (-> (& a i64) (& a i64))))

(define (ident [p : (& v i64)]) : (& v i64)
  p)

(define (main) : i64
  (let
    [a : i64 21]
    [o : (OpsR a) (OpsR ident)]
    [free (OpsR ident)]
    (+ (deref (o.get (& a))) (deref (free.get (& a))))))