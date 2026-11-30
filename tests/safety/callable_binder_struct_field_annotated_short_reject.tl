;; #9090: twin of callable_binder_struct_field_annotated. The annotation fixes
;; the struct lifetime to `long`, so a short borrow cannot go through the field.
(defstruct Ops
  (:lifetimes a)
  (get (-> (& a i64) (& a i64))))

(define (ident [p : (& v i64)]) : (& v i64)
  p)

(define (main) : i64
  (let
    [long : i64 1]
    [slot : (& long i64) (& long)]
    [ops : (Ops long) (Ops ident)]
    (let
      [short : i64 5]
      (set! slot (ops.get (& short))))
    (deref slot)))