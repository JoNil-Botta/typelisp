;; C285: a global of a stdlib move-only type stays borrowed (a parameter) across
;; a call of a function value that grows it through the stdlib vector API.
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector String) as svec)

(define names : svec.Vec
  (svec.new))

;; Borrows a temporary that has a cleanup: once the effect graph collects it,
;; bodies typed later may still add cleanup edges (the graph grows), which is
;; when a body is normalized once with its predicted global writes.
(define (temp-len) : i64
  (string.string-length (& (string.int->string 12345))))

(define (warm [v : (& svec.Vec)]) : i64
  (+ (svec.len v) (temp-len)))

(define (add-one!) : unit
  (svec.push-ref! (&mut names) (string.int->string 7)))

(define (invoke [f : (-> unit)]) : unit
  (f))

(define (len-after-call [v : (& svec.Vec)]) : i64
  (invoke add-one!)
  (svec.len v))

(define (main) : i64
  (warm (& names))
  (len-after-call (& names)))