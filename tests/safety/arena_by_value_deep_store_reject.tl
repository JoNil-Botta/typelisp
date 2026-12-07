;; #10616 control: the store into a global happens two calls deep.
(import stdlib.string)

(define kept : String
  "")

(define (store [text : String]) : unit
  (set! kept text))

(define (forward [text : String]) : unit
  (store text))

(define (main) : i64
  (with-arena r (forward (string.int->string 1234567)))
  (string.string-length (& kept)))