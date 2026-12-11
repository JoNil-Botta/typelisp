;; C281 review probe y01: control: a leaker of another signature bound only
;; locally is not reached; admitted.
(import stdlib.string)

(define leaked : String
  "")

(define (leak [x : i32]) : i32
  (set! leaked (string.append "leak-" "cfunc"))
  x)

(define (call-c [f : (CFunc non-null (-> i64 i64))]) : i64
  (f 1))

(define (main) : i64
  (let
    [_keep : (-> i32 i32) leak]
    [f : (CFunc non-null (-> i64 i64))
      (c-fn-check (ptr-null : (CFunc nullable (-> i64 i64))))]
    (with-scratch (call-c f))
    0))