;; An indirect call inside with-arena reaches a function that stores a fresh allocation in a global.
(import stdlib.io)
(import stdlib.arena)
(import stdlib.string)

(define kept : String
  "")

(define (setter) : unit
  (set! kept (string.int->string 1234567890)))

(define (main) : i64
  (let
    [f : (-> unit) setter]
    (with-arena p (f))
    (+ 32 (string.string-length kept))))