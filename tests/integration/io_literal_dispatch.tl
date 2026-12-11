(import stdlib.io)

(define (main) : i64
  (let
    [__tl_print_literal : String "caller"]
    (io.print "π")
    (io.println " café")
    (io.eprint "λ")
    (io.eprintln " déjà")
    (io.print "{{")
    (io.println "}}")
    (io.eprintln "{{ok}}")
    (io.println "{}" __tl_print_literal)
    42))