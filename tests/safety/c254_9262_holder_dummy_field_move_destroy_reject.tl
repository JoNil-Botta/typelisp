;; #9262: struct-wrapped atomic arena alongside a sibling atomic arena must
;; preserve dropped-spawn marks when moved out via `(let [owner h.a] ...)` and
;; reject `destroy-safe!`.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(defstruct Holder
  (:lifetimes r)
  (a (arena.Arena r)))

(define (main) : i64
  (let
    [dummy (arena.make-atomic)]
    [h (Holder (arena.make-atomic))]
    [text (in-arena h.a (string.append "owned" "-text"))]
    (match (ti.spawn
      (lambda () : i64
        (string-length text)))
      [(ti.I64SpawnOk _) unit]
      [(ti.I64SpawnErr _) unit])
    (let
      [owner h.a]
      (arena.destroy-safe! owner))
    (arena.destroy-safe! dummy)
    42))
