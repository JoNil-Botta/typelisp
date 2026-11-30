;; #9090: twin of callable_binder_struct_field_nested, reference first.
(defstruct Ops
  (:lifetimes a)
  (get (-> (& a i64) (& a i64))))

(define (ident [p : (& v i64)]) : (& v i64)
  p)

(defstruct PackRev
  (:lifetimes a)
  (v (& a i64))
  (ops (Ops a)))

(define (main) : i64
  (let
    [long : i64 1]
    [slot : (& long i64) (& long)]
    [pack (PackRev (& long) (Ops ident))]
    (let
      [short : i64 5]
      (set! slot (pack.ops.get (& short))))
    (deref slot)))