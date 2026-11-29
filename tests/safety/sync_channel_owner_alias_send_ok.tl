(import stdlib.arena)
(import stdlib.string)
(import stdlib.sync)
(import (sync.channel String) as texts)

;; A second authority for the same ring publishes; the first one receives.
(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    (match (texts.create 1)
      [(CreateErr _) 1]
      [(CreateOk channel)
        (match (texts.share (& channel))
          [(ShareErr) 2]
          [(Shared alias)
            (match (texts.send
              (& alias)
              (in-arena owner (string.append "shared" "-ring")))
              [(SendOk)
                (match (texts.recv (& channel))
                  [(RecvOk message)
                    (if (and
                      (string.eq message "shared-ring")
                      (texts.close (& channel)))
                      42
                      3)]
                  [_ 4])]
              [_ 5])])])))