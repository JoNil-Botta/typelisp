(import stdlib.format)

(define (main) : i64
  (match (format.writeln!)
    [(FormatOk) 0]
    [(FormatErr _) 1]))