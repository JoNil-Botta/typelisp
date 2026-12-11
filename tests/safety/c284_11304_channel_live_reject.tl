;; #11304: helper calling with-escape on an atomic arena must reject when a channel-sent value from that arena is live.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.sync)
(import (sync.channel String) as texts)

(define (rewind-it [a : (arena.Arena r)]) : i64
  (with-escape a (string.string-length (string.append "XXXXXXXX" "YYYYYYYY"))))

(define (main) : i64
  (let
    [owner (arena.make-atomic)]
    (match (texts.create 1)
      [(CreateErr _) 1]
      [(CreateOk ch-owned)
        (with
          ([ch ch-owned texts.release])
          (match (texts.send
            (& ch)
            (in-arena owner (string.append "abcdefgh" "ijklmnop")))
            [(SendOk)
              (let
                [junk (rewind-it owner)]
                (match (texts.recv (& ch))
                  [(RecvOk msg)
                    (if (string.eq msg "abcdefghijklmnop")
                      42
                      (+ 100 junk))]
                  [_ 4]))]
            [_ 2]))])))