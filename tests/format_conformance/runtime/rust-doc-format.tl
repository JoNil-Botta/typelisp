(import stdlib.format)
(import stdlib.io)

(define (make-string
  ;; Both parameters are referenced by the generated lexical capture.
  ;; lint-allow: unused-variable
  [a : u32]
  ;; lint-allow: unused-variable
  [b : String]) : String
  (format.format "{b} {a}"))

(define (main) : i64
  (io.println "{}" (format.format "Hello"))
  (io.println "{}" (format.format "Hello, {}!" "world"))
  (io.println "{}" (format.format "The number is {}" 1))
  (io.println "{}" (format.format "{value}" (format.named value 4)))
  (let
    ;; lint-allow: unused-variable
    [people "Rustaceans"]
    (io.println "{}" (format.format "Hello {people}!")))
  (io.println "{}" (format.format "{1} {} {0} {}" 1 2))
  (io.println "{}" (format.format "{argument}" (format.named argument "test")))
  (io.println "{}" (format.format "{name} {}" 1 (format.named name 2)))
  (io.println
    "{}"
    (format.format
      "{a} {c} {b}"
      (format.named a "a")
      (format.named b 'b')
      (format.named c 3)))
  (let
    ;; lint-allow: unused-variable
    [argument (+ 2 2)]
    (io.println "{}" (format.format "{argument}")))
  (io.println "{}" (make-string (cast 927 : u32) "label"))
  (io.println "{}" (format.format "test"))
  (io.println "{}" (format.format "hello {}" "world!"))
  (io.println "{}" (format.format "x = {}, y = {val}" 10 (format.named val 30)))
  (let
    ;; lint-allow: unused-variable
    [x 1]
    ;; lint-allow: unused-variable
    [y 2]
    (io.println "{}" (format.format "{x} + {y} = 3")))
  0)