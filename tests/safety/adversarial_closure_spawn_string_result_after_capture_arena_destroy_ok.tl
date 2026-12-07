;; A joined String result lives in the task's own arena and survives destroying the captured value's arena.
(import stdlib.arena)
(import stdlib.thread)
(import stdlib.string)

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [text : String (in-arena owner (string.int->string 1234567890))]
    (match (thread.spawn-string
      (lambda () : String
        text))
      [(ThreadStringSpawnErr _) 1]
      [(ThreadStringSpawnOk w)
        (match (thread.join-string w)
          [(ThreadStringJoinOk r)
            (arena.destroy-safe! owner)
            (+ 32 (string.string-length r))]
          [(ThreadStringJoinErr _) 2])])))