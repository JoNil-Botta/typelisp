;; A joined spawn-string result is a copy and survives its source arena.
(import stdlib.thread)
(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (let
    [a (arena.make-atomic)]
    (match (thread.spawn-string
      (lambda () : String
        (in-arena a (string.int->string 123456789))))
      [(ThreadStringSpawnErr _) 1]
      [(ThreadStringSpawnOk worker)
        (match (thread.join-string worker)
          [(ThreadStringJoinOk text)
            (arena.destroy-safe! a)
            (string.string-length (& text))]
          [(ThreadStringJoinErr _) 2])])))