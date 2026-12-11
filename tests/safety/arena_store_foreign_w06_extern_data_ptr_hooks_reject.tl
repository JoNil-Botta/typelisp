;; C281 review probe w06: a struct of callbacks passed by pointer to an extern
;; data C function pointer; must stay E0205.
(import stdlib.string)

(define leaked : String
  "")

(define (leak [x : i64]) : i64
  (set! leaked (string.append "leak-" "x"))
  x)

(define (mkf) : (CFunc non-null (-> i32 i32))
  (c-fn-check (ptr-null : (CFunc nullable (-> i32 i32)))))

(defstruct Hooks
  (on-step (-> i64 i64)))

(extern reg (:symbol "probe_reg") : (CFunc non-null (-> (MutPtr Hooks) i32)))

(define (go2 [f : (CFunc non-null (-> i32 i32))] [e : (-> i64 i64)]) : i32
  (let
    [h : Hooks (Hooks e)]
    (reg
      (unsafe
        (ptr-addr-of h)))))

(define (main) : i64
  (with-scratch (go2 (mkf) leak))
  0)