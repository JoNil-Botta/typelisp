;; #10616 control: a call through a closure returned from another function;
;; the closure stores its argument into a global.
(import stdlib.string)

(define kept : String
  "")

(define (make-store) : (-> String i64)
  (lambda ([text : String]) : i64
    (set! kept text)
    0))

(define (main) : i64
  (let
    [f : (-> String i64) (make-store)]
    (with-arena r (f (string.int->string 1234567)))))