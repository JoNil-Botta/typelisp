;; #10274: no constructor argument and no expected type choose `a`, so an
;; unannotated binding fixes it once to the innermost lifetime visible at the
;; binding; the value's type is then checked as if annotated with it. An
;; expected type still chooses where it pins the lifetime.
(defstruct Ops
  (:lifetimes a)
  (get (-> (& a i64) i64)))

(defstruct OpsI
  (:lifetimes a)
  (get (-> (& a i64) (& a i64))))

(defstruct Wrap
  (:lifetimes b)
  (ops (Ops b)))

(define (read-it [p : (& v i64)]) : i64
  (deref p))

(define (ident [p : (& v i64)]) : (& v i64)
  p)

(define (mk [_x : (& r i64)]) : (Ops r)
  (Ops read-it))

(define (main) : i64
  (let
    [x : i64 5]
    [ops (Ops read-it)]
    [elided
      (Ops
        (lambda ([p : (& i64)]) : i64
          (deref p)))]
    [inv (OpsI ident)]
    [made (mk (& x))]
    [w : (Wrap x) (Wrap (Ops read-it))]
    (+
      (+ (ops.get (& x)) (elided.get (& x)))
      (+ (deref (inv.get (& x))) (+ (made.get (& x)) (+ (w.ops.get (& x)) 17))))))