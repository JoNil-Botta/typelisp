;; #10616 control: a function calls its function parameter, whose target is
;; unknown there, with an arena value; the call that passes a storing function
;; checks it as if called under the arena.
(import stdlib.string)

(define kept : String
  "")

(define (store [text : String]) : i64
  (set! kept text)
  0)

(define (run [f : (-> String i64)]) : i64
  (with-arena r (f (string.int->string 1234567))))

(define (main) : i64
  (run store))