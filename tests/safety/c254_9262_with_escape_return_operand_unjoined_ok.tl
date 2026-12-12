;; #9262: `with-escape` on an atomic arena never rewinds it, so it is safe beside
;; a value of the arena sent to a channel by a return operand in the form.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.sync)
(import (sync.channel String) as texts)
(import stdlib.io)
(import stdlib.time)

(extern (tl_arena_poison_enable) : unit)

(define (main) : i64
  (begin
    (tl_arena_poison_enable)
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
                  [(SendOk)
                    (match (texts.recv (& channel))
                      [(RecvOk got)
                        (if (string.eq got "owned-text")
                          42
                          102)]
                      [_ 4])]
                  [_ 0]))))]))))