;; #9262: capturing lambda sending an atomic-arena String to a channel must
;; propagate the channel-send thread-user mark cleanly and reject
;; `destroy-safe!` with E0212 (not E0200).
(import stdlib.arena)
(import stdlib.sync)
(import (sync.channel String) as texts)
(import stdlib.string)

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [send-it
      (lambda () : i64
        (match (texts.create 1)
          [(texts.CreateErr _) 1]
          [(texts.CreateOk channel-owned)
            (with
              ([channel channel-owned texts.release])
              (let
                [message : String
                  (in-arena owner (string.append "owned" "-message"))]
                (match (texts.send (& channel) message)
                  [(texts.SendOk) 42]
                  [(texts.SendCommittedPoisoned) 42]
                  [(texts.SendErr _ _) 2])))]))]
    [res : i64 (send-it)]
    (arena.destroy-safe! owner)
    res))