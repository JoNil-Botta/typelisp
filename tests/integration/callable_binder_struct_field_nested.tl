;; #9090: as callable_binder_struct_field_argument, for a constructor nested
;; in a constructor whose reference field chooses the shared lifetime.
(defstruct Ops
  (:lifetimes a)
  (get (-> (& a i64) i64)))

(defstruct Pack
  (:lifetimes a)
  (ops (Ops a))
  (v (& a i64)))

(defstruct PackRev
  (:lifetimes a)
  (v (& a i64))
  (ops (Ops a)))

(define (read-it [p : (& v i64)]) : i64
  (deref p))

(define (main) : i64
  (let
    [one : i64 20]
    [two : i64 22]
    [pack (Pack (Ops read-it) (& one))]
    [rev (PackRev (& two) (Ops read-it))]
    (+ (pack.ops.get pack.v) (rev.ops.get rev.v))))