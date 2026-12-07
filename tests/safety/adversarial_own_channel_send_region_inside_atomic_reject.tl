;; A with-arena region inside an atomic in-arena does not inherit the atomic owner proof.
(import stdlib.arena)
(import stdlib.sync)
(import (sync.channel String) as texts)
(import stdlib.string)

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    (match (texts.create 1)
      [(texts.CreateErr _) 1]
      [(texts.CreateOk channel-owned)
        (with
          ([channel channel-owned texts.release])
          (match (in-arena
            owner
            (with-arena
              r
              (match (texts.send (& channel) (string.int->string 31337))
                [(texts.SendOk) 0]
                [(texts.SendCommittedPoisoned) 0]
                [(texts.SendErr _ _) 2])))
            [0
              (match (texts.recv (& channel))
                [(texts.RecvOk s) (string.string-length (& s))]
                [(texts.RecvErr _) 3]
                [_ 4])]
            [_ 5]))])))