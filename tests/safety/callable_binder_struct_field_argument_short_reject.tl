;; #9090: twin of callable_binder_struct_field_argument, constructor first. The
;; short borrow chooses the callee's lifetime, so the result is short too.
(defstruct Ops
  (:lifetimes a)
  (get (-> (& a i64) (& a i64))))

(define (ident [p : (& v i64)]) : (& v i64)
  p)

(define (through [ops : (Ops k)] [v : (& k i64)]) : (& k i64)
  (ops.get v))

(define (main) : i64
  (let
    [long : i64 1]
    [slot : (& long i64) (& long)]
    (let
      [short : i64 5]
      (set! slot (through (Ops ident) (& short))))
    (deref slot)))