(import stdlib.arena)
(import stdlib.string)
(import stdlib.sync)
(import (sync.channel String) as texts)

(define (same [handle : arena.Arena]) : arena.Arena
  handle)

;; `alias` is a second handle to the owner's arena: the exit of
;; `with-escape alias` rewinds it.
(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [alias : arena.Arena (same owner)]
    (match (texts.create 1)
      [(CreateErr _) 1]
      [(CreateOk channel-owned)
        (with
          ([channel channel-owned texts.release])
          (let
            [code : i64
              (with-escape
                alias
                (match (texts.send
                  (& channel)
                  (in-arena owner (string.append "abcdefgh" "ijklmnop")))
                  [(SendOk) 0]
                  [_ 2]))]
            [junk : i64
              (with-escape
                alias
                (string.string-length (string.append "XXXXXXXX" "YYYYYYYY")))]
            (match (texts.recv (& channel))
              [(RecvOk message)
                (if (string.eq message "abcdefghijklmnop")
                  (+ 42 code)
                  (+ 100 junk))]
              [_ 4])))])))