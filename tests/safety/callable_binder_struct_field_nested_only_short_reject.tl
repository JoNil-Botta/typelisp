;; #9090: twin of callable_binder_struct_field_nested_only. The annotation
;; fixes both constructors' lifetime to `long`.
(defstruct Ops
  (:lifetimes a)
  (get (-> (& a i64) (& a i64))))

(defstruct Pack1
  (:lifetimes a)
  (ops (Ops a)))

(define (ident [p : (& v i64)]) : (& v i64)
  p)

(define (main) : i64
  (let
    [long : i64 1]
    [slot : (& long i64) (& long)]
    [pack : (Pack1 long) (Pack1 (Ops ident))]
    (let
      [short : i64 5]
      (set! slot (pack.ops.get (& short))))
    (deref slot)))