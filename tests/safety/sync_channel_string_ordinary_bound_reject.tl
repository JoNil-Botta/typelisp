(import stdlib.arena)
(import stdlib.sync)
(import (sync.channel String) as texts)
(import stdlib.string)

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make)]
    (match (texts.create 1)
      [(texts.CreateErr _) 1]
      [(texts.CreateOk channel)
        (let
          [message (in-arena owner (string.append "ordinary" "arena"))]
          [sent : texts.SendResult (texts.send (& channel) message)]
          42)])))