(import stdlib.arena)
(import stdlib.string)
(import stdlib.sync)
(import (sync.channel String) as texts)

;; A successful close does not release the owner: the checker tracks no
;; store contents, so the arena cannot end after a publication.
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
                  (let
                    [ok : bool (string.eq received "ab")]
                    (if (texts.close (& channel))
                      (begin
                        (arena.destroy-safe! owner)
                        (if ok
                          42
                          5))
                      6))]
                [_ 7])]
            [_ 2]))])))