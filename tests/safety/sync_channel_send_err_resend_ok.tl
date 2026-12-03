(import stdlib.arena)
(import stdlib.string)
(import stdlib.sync)
(import (sync.channel String) as texts)

;; A refused send hands its payload back with the proof of the first call.
(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    (match (texts.create 1)
      [(CreateErr _) 1]
      [(CreateOk closed-owned)
        (with
          ([closed closed-owned texts.release])
          (match (texts.create 1)
            [(CreateErr _) 2]
            [(CreateOk open-owned)
              (with
                ([open open-owned texts.release])
                (if (texts.close (& closed))
                  (match (texts.send
                    (& closed)
                    (in-arena owner (string.int->string 314)))
                    [(SendErr _ returned)
                      (match (texts.send (& open) returned)
                        [(SendOk)
                          (match (texts.recv (& open))
                            [(RecvOk message)
                              (if (and
                                (string.eq message "314")
                                (texts.close (& open)))
                                42
                                3)]
                            [_ 4])]
                        [_ 5])]
                    [_ 6])
                  7))]))])))