(import stdlib.arena)
(import stdlib.string)
(import stdlib.sync)
(import (sync.channel String) as texts)

(define (identity-text [text : String]) : String
  text)

;; in-arena tags the result with the owner but leaves the storage of `text`
;; in the default arena.
(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [text : String (string.append "default" "-arena")]
    (match (texts.create 1)
      [(CreateErr _) 1]
      [(CreateOk channel-owned)
        (with
          ([channel channel-owned texts.release])
          (match (texts.send (& channel) (in-arena owner (identity-text text)))
            [(SendOk) 42]
            [_ 2]))])))