(import stdlib.format)
(import stdlib.io)

(define (main) : unit
  (let
    [arguments (format.args "<{:03}>" (cast 7 : i64))]
    (io.print arguments)
    (io.println "{:#20?}" arguments)))