;; #9090: twin of callable_binder_struct_field_enum_payload. The annotation
;; fixes the payload constructor's lifetime to `long`.
(defstruct Ops
  (:lifetimes a)
  (get (-> (& a i64) (& a i64))))

(defenum MaybeOps
  (:lifetimes a)
  (Has (Ops a))
  (Empty))

(define (ident [p : (& v i64)]) : (& v i64)
  p)

(define (main) : i64
  (let
    [long : i64 1]
    [slot : (& long i64) (& long)]
    [m : (MaybeOps long) (MaybeOps.Has (Ops ident))]
    (let
      [short : i64 5]
      (match m
        [(Has ops) (set! slot (ops.get (& short)))]
        [(Empty) unit]))
    (deref slot)))