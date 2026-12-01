(import stdlib.format)
(import stdlib.io)

(define (main) : i64
  (io.println "{}" (format.format "{} {:?}" 3 4))
  (io.println "{}" (format.format "{} {:?}" 'a' 'b'))
  (io.println "{}" (format.format "{} {:?}" "foo\n" "bar\n"))
  (io.println "The value is {}" 1.5)
  0)