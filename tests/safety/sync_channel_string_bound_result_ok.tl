(import stdlib.arena)
(import stdlib.sync)
(import (sync.channel String) as texts)
(import stdlib.string)

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    (match (texts.create 1)
      [(texts.CreateErr _) 1]
      [(texts.CreateOk channel-owned)
        (with
          ([channel channel-owned texts.release])
          (let
            [message (in-arena owner (string.append "atom" "ic"))]
            [sent : texts.SendResult (texts.send (& channel) message)]
            (match sent
              [(texts.SendOk) 42]
              [(texts.SendCommittedPoisoned) 42]
              [(texts.SendErr _ _) 2])))])))