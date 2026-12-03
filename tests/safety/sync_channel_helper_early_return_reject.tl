(import stdlib.arena)
(import stdlib.string)
(import stdlib.sync)
(import (sync.channel String) as texts)

;; The tail is a fresh allocation, but the early return hands back `text`,
;; whose storage is in the default arena.
(define (launder [text : String] [flag : bool]) : String
  (begin
    (when flag (return text))
    (string.append "a" "b")))

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [text : String (string.append "default" "-arena")]
    (match (texts.create 1)
      [(CreateErr _) 1]
      [(CreateOk channel-owned)
        (with
          ([channel channel-owned texts.release])
          (match (texts.send (& channel) (in-arena owner (launder text true)))
            [(SendOk) 42]
            [_ 2]))])))