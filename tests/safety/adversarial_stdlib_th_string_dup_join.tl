;; #7063 #10898 adversarial stdlib: reading a joined String task token is rejected by opaque task fields.
(import stdlib.thread)
(import stdlib.string)
(import (thread.handle i64) as hi64)

(define (main) : i64
  (match (thread.spawn-string
    (lambda () : String
      (string.int->string 4242)))
    [(thread.ThreadStringSpawnOk h)
      (let
        [tok : i64 h.token]
        [a : i64
          (match (thread.join-string h)
            [(thread.ThreadStringJoinOk s) (string.string-length (& s))]
            [_ 100])]
        [b : i64
          (match (thread.join-string (thread.ThreadString tok ""))
            [(thread.ThreadStringJoinOk s) 100]
            [_ 38])]
        (+ a b))]
    [(thread.ThreadStringSpawnErr m) 1]))