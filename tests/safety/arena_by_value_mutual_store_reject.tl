;; #10616 control: mutually recursive callees, one of which stores its
;; by-value argument into a global.
(import stdlib.string)

(define kept : String
  "")

(define (ping [text : String] [n : i64]) : unit
  (if (<= n 0)
    (set! kept text)
    (pong text (- n 1))))

(define (pong [text : String] [n : i64]) : unit
  (ping text n))

(define (main) : i64
  (with-arena r (pong (string.int->string 1234567) 3))
  (string.string-length (& kept)))