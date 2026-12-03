(import stdlib.arena)
(import stdlib.string)
(import stdlib.sync)
(import (sync.channel String) as texts)

;; `scratch` is another local arena: the exits of its `with-escape` forms
;; leave the owner's allocation in place.
(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [scratch : arena.Arena (arena.make)]
    (match (texts.create 1)
      [(CreateErr _) 1]
      [(CreateOk channel-owned)
        (with
          ([channel channel-owned texts.release])
          (let
            [code : i64
              (with-escape
                scratch
                (match (texts.send
                  (& channel)
                  (in-arena owner (string.append "abcdefgh" "ijklmnop")))
                  [(SendOk) 0]
                  [_ 2]))]
            [junk : i64
              (with-escape
                scratch
                (string.string-length (string.append "XXXXXXXX" "YYYYYYYY")))]
            (match (texts.recv (& channel))
              [(RecvOk message)
                (if (string.eq message "abcdefghijklmnop")
                  (+ 42 code)
                  (+ 100 junk))]
              [_ 4])))])))