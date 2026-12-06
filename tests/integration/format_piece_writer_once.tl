(import stdlib.format)
(import stdlib.io)

;; The piece writer expression runs once for the whole template.
(define (main) : i64
  (let
    [k : i64 0]
    (match (format.format-dispatch-with-piece-writer
      "a{}b{}c"
      (operands 1 2)
      0
      io.format-stdout-write-raw
      1
      (begin
        (set! k (+ k 1))
        io.format-stdout-write-piece!))
      [(format.FormatOk) unit]
      [(format.FormatErr _) (set! k 99)])
    (io.println "k={}" k)
    0))