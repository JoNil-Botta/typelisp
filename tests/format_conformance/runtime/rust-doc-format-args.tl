(import stdlib.format)
(import stdlib.io)

(define (main) : i64
  (let
    [arguments (format.args "{} foo {:?}" 1 2)]
    (io.println "{}" (format.format "{:?}" arguments))
    (io.println "{}" (format.format "{}" arguments)))
  (io.println "{}" (format.format (format.args "hello {}" "world")))
  0)