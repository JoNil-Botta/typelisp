;; C281 probe e06: a function passed as a C varargs argument; must stay E0205.
(import stdlib.string)

(define leaked : String
  "")

(define (leak [x : i64]) : i64
  (set! leaked (string.append "leak-" "x"))
  x)

(define (go [f : (CFunc non-null (-> i32 i32))]) : i32
  (f (cast 1 : i32)))

(define (mkf) : (CFunc non-null (-> i32 i32))
  (c-fn-check (ptr-null : (CFunc nullable (-> i32 i32)))))

(extern (probe-printf [fmt : (Ptr u8)] ...) : i32 (:symbol "printf"))

(define (stash) : unit
  (probe-printf (ptr-null : (Ptr u8)) leak)
  unit)

(define (main) : i64
  (stash)
  (with-scratch (go (mkf)))
  0)