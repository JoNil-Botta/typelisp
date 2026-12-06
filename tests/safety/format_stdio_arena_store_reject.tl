(import stdlib.format)
(import stdlib.io)
(import stdlib.string)

(define (main) : i64
  (let
    [output : String ""]
    (with-arena
      scratch
      (let
        [text (format.format "{}" 42)]
        (io.println "value={}" text)
        (set! output text)))
    (string.string-length (& output))))