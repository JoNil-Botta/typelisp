(import stdlib.arena)
(import stdlib.string)
(import stdlib.sync)
(import (sync.channel String) as texts)

;; The received value is still used after the destroy of its arena.
(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    (match (texts.create 1)
      [(CreateErr _) 1]
      [(CreateOk channel-owned)
        (with
          ([channel channel-owned texts.release])
          (match (texts.send
            (& channel)
            (in-arena owner (string.append "a" "b")))
            [(SendOk)
              (match (texts.recv (& channel))
                [(RecvOk received)
                  (if (texts.close (& channel))
                    (begin
                      (arena.destroy-safe! owner)
                      (if (string.eq received "ab")
                        42
                        5))
                    6)]
                [_ 7])]
            [_ 2]))])))