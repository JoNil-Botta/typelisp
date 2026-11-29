(import decl_scope_provider as provider)

(provider.emit)

(define (main) : i64
  (if (and
    (= (relayed.read) 11)
    (= (quoted-read) 11)
    (= (quasiquoted-read) 11)
    (= (direct-read) 11)
    (= (read-choice) 11))
    (read-own)
    0))