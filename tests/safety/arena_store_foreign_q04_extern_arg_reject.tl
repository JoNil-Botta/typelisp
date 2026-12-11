;; C281 review probe q04: a function passed to a C extern outside the scratch
;; call; must stay E0205.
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

(extern (probe-reg [cb : (-> i64 i64)]) : unit (:symbol "probe_reg"))

(define (main) : i64
  (probe-reg leak)
  (with-scratch (go (mkf)))
  0)