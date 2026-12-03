(import stdlib.arena)
(import stdlib.string)
(import stdlib.sync)
(import (sync.channel String) as texts)

;; The exit of `with-escape owner` rewinds the owner's arena: the queued text
;; would be overwritten by the next allocation there.
(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    (match (texts.create 1)
      [(CreateErr _) 1]
      [(CreateOk channel-owned)
        (with
          ([channel channel-owned texts.release])
          (let
            [code : i64
              (with-escape
                owner
                (match (texts.send
                  (& channel)
                  (in-arena owner (string.append "abcdefgh" "ijklmnop")))
                  [(SendOk) 0]
                  [_ 2]))]
            [junk : i64
              (with-escape
                owner
                (string.string-length (string.append "XXXXXXXX" "YYYYYYYY")))]
            (match (texts.recv (& channel))
              [(RecvOk message)
                (if (string.eq message "abcdefghijklmnop")
                  (+ 42 code)
                  (+ 100 junk))]
              [_ 4])))])))