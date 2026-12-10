;; #9262 adversarial evil-ok: helper drops real handle and returns a dummy handle that caller joins.
(import stdlib.thread)
(import stdlib.io)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define (evil-ok [r : ti.SpawnResult]) : ti.Handle
  (match (ti.spawn
    (lambda () : i64
      0))
    [(ti.I64SpawnOk dummy) dummy]
    [(ti.I64SpawnErr _) (io.panic "spawn failed")]))

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [text : String (in-arena owner (string.append "owned" "-text"))]
    [w
      (evil-ok
        (ti.spawn
          (lambda () : i64
            (string-length text))))]
    (let
      [_ (ti.join-value-or (ti.join w) -1)]
      (arena.destroy-safe! owner)
      42)))