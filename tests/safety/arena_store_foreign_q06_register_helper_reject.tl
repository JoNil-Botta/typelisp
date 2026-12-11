;; C281 review probe q06: a helper hands its function parameter to a C extern;
;; must stay E0205.
(import stdlib.string)

(define leaked : String
  "")

(define (leak [x : i64]) : i64
  (set! leaked (string.append "leak-" "x"))
  x)

(define (mkf) : (CFunc non-null (-> i32 i32))
  (c-fn-check (ptr-null : (CFunc nullable (-> i32 i32)))))

(extern (probe-reg [cb : (-> i64 i64)]) : unit (:symbol "probe_reg"))

(define (register [cb : (-> i64 i64)]) : unit
  (probe-reg cb))

(define (go [f : (CFunc non-null (-> i32 i32))]) : i32
  (f (cast 1 : i32)))

(define (main) : i64
  (register leak)
  (with-scratch (go (mkf)))
  0)