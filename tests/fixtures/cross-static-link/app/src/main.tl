(import producer.src.lib as producer)
(import stdlib.io)

(define (main) : i64
  (let
    [text : String (io.arg 1)]
    (io.print "Cross package: {}\n" text)
    (producer.answer (& text))))