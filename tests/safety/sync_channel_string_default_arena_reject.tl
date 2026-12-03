(import stdlib.sync)
(import (sync.channel String) as texts)
(import stdlib.string)

(define (main) : i64
  (match (texts.create 1)
    [(texts.CreateErr _) 1]
    [(texts.CreateOk channel-owned)
      (with
        ([channel channel-owned texts.release])
        (let
          [message : String (string.append "not-" "transferable")]
          (match (texts.send (& channel) message)
            [(texts.SendOk) 42]
            [(texts.SendCommittedPoisoned) 42]
            [(texts.SendErr _ _) 2])))]))