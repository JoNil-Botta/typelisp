(import stdlib.arena)
(import stdlib.string)
(import stdlib.sync)
(import (sync.channel String) as texts)

(defmacro (leave [value : Expr]) : Expr
  `(return ,value))

;; The early return comes from a macro expansion.
(define (launder [text : String] [flag : bool]) : String
  (begin
    (if flag
      (leave text)
      unit)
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