;; #9090: twin of callable_binder_struct_field_nested, constructor first. The
;; reference field fixes the shared lifetime to `long`.
(defstruct Ops
  (:lifetimes a)
  (get (-> (& a i64) (& a i64))))

(define (ident [p : (& v i64)]) : (& v i64)
  p)

(defstruct Pack
  (:lifetimes a)
  (ops (Ops a))
  (v (& a i64)))

(define (main) : i64
  (let
    [long : i64 1]
    [slot : (& long i64) (& long)]
    [pack (Pack (Ops ident) (& long))]
    (let
      [short : i64 5]
      (set! slot (pack.ops.get (& short))))
    (deref slot)))