(import stdlib.io)
(import stdlib.string)

(define (main) : i64
  (with-arena
    scratch
    (let
      [text (string.int->string 142)]
      [view (string.substring-view (& text) 1 2)]
      (io.print "literal ")
      (io.print "{{{}}}:" view)
      (io.print-format "{}\n" (string.int->string 42))
      (io.println "{} {:04} {}" "value" 7 text)
      (io.print "{}" view)
      (io.println)
      (io.eprint "err {}:" view)
      (io.eprintln "{} {:04} {}" "warn" 7 text)
      0)))