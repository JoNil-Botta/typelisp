;; #9262: replace! discards old unjoined handle, then joins replacement, then destroy.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [text1 : String (in-arena owner (string.append "owned" "-text"))]
    [text2 : String (in-arena owner (string.append "other" "-text"))]
    (match (ti.spawn
      (lambda () : i64
        (string-length text1)))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w)
        (match (ti.spawn
          (lambda () : i64
            (string-length text2)))
          [(ti.I64SpawnErr _) 2]
          [(ti.I64SpawnOk w2)
            (begin
              (replace! w w2)
              (let
                [_ (ti.join-value-or (ti.join w) -1)]
                (arena.destroy-safe! owner)
                42))])])))