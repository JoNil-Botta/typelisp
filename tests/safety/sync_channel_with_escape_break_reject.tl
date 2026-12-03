(import stdlib.arena)
(import stdlib.string)
(import stdlib.sync)
(import (sync.channel String) as texts)

;; Leaving `with-escape owner` through `break` rewinds the owner's arena too.
(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [round : i64 0]
    (match (texts.create 1)
      [(CreateErr _) 1]
      [(CreateOk channel-owned)
        (with
          ([channel channel-owned texts.release])
          (while (< round 1)
            (set! round (+ round 1))
            (with-escape
              owner
              (begin
                (match (texts.send
                  (& channel)
                  (in-arena owner (string.append "abcdefgh" "ijklmnop")))
                  [(SendOk) unit]
                  [_ unit])
                (break))))
          (let
            [junk : i64
              (with-escape
                owner
                (string.string-length (string.append "XXXXXXXX" "YYYYYYYY")))]
            (match (texts.recv (& channel))
              [(RecvOk message)
                (if (string.eq message "abcdefghijklmnop")
                  42
                  (+ 100 junk))]
              [_ 4])))])))