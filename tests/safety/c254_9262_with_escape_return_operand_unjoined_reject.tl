;; #9262: return inside with-escape whose operand sends an atomic-arena value to a channel.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.sync)
(import (sync.channel String) as texts)

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [text : String (in-arena owner (string.append "owned" "-text"))]
    (match (texts.create 1)
      [(CreateErr _) 1]
      [(CreateOk channel-owned)
        (with
          ([channel channel-owned texts.release])
          (with-escape
            owner
            (return
              (match (texts.send (& channel) text)
                [(SendOk) 42]
                [_ 0]))))])))