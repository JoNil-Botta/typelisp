;; Thread users are a flow fact: a destroy on the path that sent nothing is
;; accepted.
(import stdlib.arena)
(import stdlib.sync)
(import (sync.channel String) as texts)
(import stdlib.string)

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [send? : bool false]
    (match (texts.create 1)
      [(texts.CreateErr _) 1]
      [(texts.CreateOk channel-owned)
        (with
          ([channel channel-owned texts.release])
          (if send?
            (let
              [_delivery
                (texts.send
                  (& channel)
                  (in-arena owner (string.append "owned" "-message")))]
              0)
            (begin
              (arena.destroy-safe! owner)
              0)))])))