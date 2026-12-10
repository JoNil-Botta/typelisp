;; #9262: module-global container atomic arena (`g-h.a`) must reject
;; `with-escape g-h.a` after a spawned thread handle is dropped.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(defstruct Holder
  (:lifetimes r)
  (a (arena.Arena r)))

(define g-h
  (Holder (arena.make-atomic)))

(define (main) : i64
  (let
    [text (in-arena g-h.a (string.append "owned" "-text"))]
    (match (ti.spawn
      (lambda () : i64
        (string-length text)))
      [(ti.I64SpawnErr _) unit]
      [(ti.I64SpawnOk _) unit])
    (with-escape g-h.a (in-arena g-h.a 42))))