(import stdlib.format)
(import stdlib.io)

(define (main) : i64
  (io.println "Hello {0} is {1:.5}" "x" 0.01)
  (io.println "Hello {1} is {2:.0$}" (cast 5 : i64) "x" 0.01)
  (io.println "Hello {0} is {2:.1$}" "x" (cast 5 : i64) 0.01)
  (io.println "Hello {} is {:.*}" "x" (cast 5 : i64) 0.01)
  (io.println "Hello {1} is {2:.*}" (cast 5 : i64) "x" 0.01)
  (io.println "Hello {} is {2:.*}" "x" (cast 5 : i64) 0.01)
  (io.println
    "Hello {} is {number:.prec$}"
    "x"
    (format.named prec (cast 5 : i64))
    (format.named number 0.01))
  (io.println
    "{}, `{name:.*}` has 3 fractional digits"
    "Hello"
    (cast 3 : i64)
    (format.named name 1234.56))
  (io.println
    "{}, `{name:.*}` has 3 characters"
    "Hello"
    (cast 3 : i64)
    (format.named name "1234.56"))
  (io.println
    "{}, `{name:>8.*}` has 3 right-aligned characters"
    "Hello"
    (cast 3 : i64)
    (format.named name "1234.56"))
  0)