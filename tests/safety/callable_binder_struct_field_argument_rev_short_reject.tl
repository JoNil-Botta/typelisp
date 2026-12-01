;; #9090: twin of callable_binder_struct_field_argument, reference first.
(defstruct Ops
  (:lifetimes a)
  (get (-> (& a i64) (& a i64))))

(define (ident [p : (& v i64)]) : (& v i64)
  p)

(define (through-rev [v : (& k i64)] [ops : (Ops k)]) : (& k i64)
  (ops.get v))

(define (main) : i64
  (let
    [long : i64 1]
    [slot : (& long i64) (& long)]
    (let
      [short : i64 5]
      (set! slot (through-rev (& short) (Ops ident))))
    (deref slot)))