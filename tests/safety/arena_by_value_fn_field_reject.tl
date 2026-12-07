;; #10616 control: a call through a struct field holding a function pointer;
;; a storing function of that type has its value taken.
(import stdlib.string)

(define kept : String
  "")

(define (store [text : String]) : i64
  (set! kept text)
  0)

(define (measure [text : String]) : i64
  (string.string-length (& text)))

(defstruct Sink
  (write (-> String i64)))

(define (main) : i64
  (let
    [unused : Sink (Sink store)]
    [sink : Sink (Sink measure)]
    (with-arena r (sink.write (string.int->string 1234567)))))