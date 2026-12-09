;; #10939 positive control: joining spawned task then destroying atomic arena outside lambda succeeds.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [text : String (in-arena owner (string.int->string 12))]
    (match (ti.spawn
      (lambda () : i64
        (string.string-length text)))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w)
        (match (ti.join w)
          [(ti.I64JoinOk n)
            (arena.destroy-safe! owner)
            (+ n 40)]
          [_ 2])])))