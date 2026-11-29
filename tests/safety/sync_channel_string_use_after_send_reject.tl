(import stdlib.arena)
(import stdlib.sync)
(import (sync.channel String) as texts)
(import stdlib.string)

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    (match (texts.create 1)
      [(texts.CreateErr _) 1]
      [(texts.CreateOk channel)
        (let
          [message : String (in-arena owner (string.append "owned" "-message"))]
          [sent : texts.SendResult (texts.send (& channel) message)]
          [after : i64 (string-length message)]
          (match sent
            [(texts.SendOk) after]
            [(texts.SendCommittedPoisoned) after]
            [(texts.SendErr _ _) 2]))])))