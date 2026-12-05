;; Sending an owner-tagged value on one path gives the atomic arena thread
;; users on the joined path: the destroy after the join is rejected.
(import stdlib.arena)
(import stdlib.sync)
(import (sync.channel String) as texts)
(import stdlib.string)

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [send? : bool true]
    (match (texts.create 1)
      [(texts.CreateErr _) 1]
      [(texts.CreateOk channel)
        (begin
          (if send?
            (let
              [_delivery
                (texts.send
                  (& channel)
                  (in-arena owner (string.append "owned" "-message")))]
              unit)
            unit)
          (arena.destroy-safe! owner)
          0)])))