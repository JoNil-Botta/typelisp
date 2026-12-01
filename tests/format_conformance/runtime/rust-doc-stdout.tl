(import stdlib.format)
(import stdlib.io)

(define (main) : i64
  (io.print "Hello {}!" "world")
  (io.println "I have a newline {}" "character at the end")
  (io.print "this ")
  (io.print "will ")
  (io.print "be ")
  (io.print "on ")
  (io.print "the ")
  (io.print "same ")
  (io.print "line ")
  (io.print "this string has a newline, why not choose println! instead?\n")
  (io.println "hello there!")
  (io.println "format {} arguments" "some")
  (let
    ;; lint-allow: unused-variable
    [local "some"]
    (io.println "format {local} arguments"))
  (io.print (format.args "print with a {}" "macro"))
  (io.print (format.args ", or a {} too" "function"))
  0)