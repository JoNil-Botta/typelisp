;; #11304: a helper that with-escapes an atomic arena keeps a value of it sent to a
;; channel.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.sync)
(import (sync.channel String) as texts)
(import stdlib.time)

(extern (tl_arena_poison_enable) : unit)

(define (rewind-it [a : (arena.Arena r)]) : i64
  (with-escape
    a
    (let
      [_ (time.sleep-ms 40)]
      (string.string-length (string.append "XXXXXXXX" "YYYYYYYY")))))

(define (main) : i64
  (begin
    (tl_arena_poison_enable)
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
              [_ 2]))]))))