;; C277 review probe (p2_ptr_hooks): must stay E0205.
;; C function pointer taking a pointer to a struct holding a TypeLisp callback.
(import stdlib.string)

(defstruct Hooks
  (on-step (-> i64 i64)))

(define leaked : String
  "")

(define (leak [x : i64]) : i64
  (set! leaked (string.append "leak-" "hook"))
  x)

(define (go [f : (CFunc non-null (-> (MutPtr Hooks) i64))] [h : (MutPtr Hooks)]) : i64
  (f h))

(define (main) : i64
  (let
    [hooks : Hooks (Hooks leak)]
    [f : (CFunc non-null (-> (MutPtr Hooks) i64))
      (c-fn-check (ptr-null : (CFunc nullable (-> (MutPtr Hooks) i64))))]
    (with-scratch
      (go
        f
        (unsafe
          (ptr-addr-of hooks))))
    0))