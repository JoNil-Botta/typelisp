(import stdlib.byte_buf)
(import stdlib.format)
(import stdlib.io)
(import stdlib.text_buf)

(define (ok? [result : format.FormatResult]) : bool
  (match result
    [(FormatOk) true]
    [(FormatErr _) false]))

(define (main) : i64
  (let
    [writer (byte_buf.with-capacity 128)]
    (unless (ok? (format.write! writer "Hello {}!" "world")) (return 1))
    (unless (ok? (format.writeln! writer)) (return 1))
    (unless (ok? (format.write! writer "test")) (return 1))
    (unless (ok? (format.write! writer "formatted {}" "arguments")) (return 1))
    (unless (ok? (format.writeln! writer)) (return 1))
    (unless (ok? (format.writeln! writer "test")) (return 1))
    (unless
      (ok? (format.writeln! writer "formatted {}" "arguments"))
      (return 1))
    (let
      [text (text_buf.empty)]
      (unless (ok? (format.write! text "{} {}" "abc" 123)) (return 1))
      (unless
        (ok? (format.write! writer "s = {:?}" (text_buf.render text)))
        (return 1)))
    (io.stdout-write (byte_buf.as-bytes (& writer))))
  0)