(import stdlib.format)
(import stdlib.io)

(define (main) : i64
  (io.println "Hello {:5}!" "x")
  (io.println "Hello {:1$}!" "x" (cast 5 : i64))
  (io.println "Hello {1:0$}!" (cast 5 : i64) "x")
  (io.println "Hello {:width$}!" "x" (format.named width (cast 5 : i64)))
  (let
    ;; lint-allow: unused-variable
    [width : i64 5]
    (io.println "Hello {:width$}!" "x"))
  0)