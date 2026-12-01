(import stdlib.byte_buf)
(import stdlib.format)
(import stdlib.io)

(define (ok? [result : format.FormatResult]) : bool
  (match result
    [(FormatOk) true]
    [(FormatErr _) false]))

(define (main) : i64
  (let
    [arguments (format.args "inner={:03}" (cast 7 : i64))]
    [writer (byte_buf.with-capacity 64)]
    (unless (ok? (format.write! writer arguments)) (return 1))
    (unless (ok? (format.writeln! writer "[{:#20X?}]" arguments)) (return 2))
    (io.stdout-write (byte_buf.as-bytes (& writer)))
    0))