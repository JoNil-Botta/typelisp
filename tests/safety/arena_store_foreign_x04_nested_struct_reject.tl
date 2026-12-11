;; C281 review probe x04: the address of a nested struct holding the function
;; parameter; must stay E0205.
(import stdlib.string)

(define leaked : String
  "")

(define (leak [x : i64]) : i64
  (set! leaked (string.append "leak-" "x"))
  x)

(define (mkf) : (CFunc non-null (-> i32 i32))
  (c-fn-check (ptr-null : (CFunc nullable (-> i32 i32)))))

(defstruct Inner
  (cb (-> i64 i64)))

(defstruct Outer
  (n i64)
  (inner Inner))

(define (go2 [f : (CFunc non-null (-> i32 i32))] [e : (-> i64 i64)]) : i32
  (let
    [o : Outer (Outer 1 (Inner e))]
    (unsafe
      (ptr->int (ptr-addr-of o))))
  (f (cast 1 : i32)))

(define (main) : i64
  (with-scratch (go2 (mkf) leak))
  0)