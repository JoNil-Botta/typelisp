;; A higher-order callee inside with-arena is passed a function that stores an allocation in a global.
(import stdlib.io)
(import stdlib.arena)
(import stdlib.string)

(define kept : String
  "")

(define (setter) : unit
  (set! kept (string.int->string 1234567890)))

(define (run [f : (-> unit)]) : unit
  (f))

(define (main) : i64
  (with-arena p (run setter))
  (+ 32 (string.string-length kept)))