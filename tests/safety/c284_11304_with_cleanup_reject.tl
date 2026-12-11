;; #11304: custom `with` cleanup calling with-escape on an atomic arena holder must reject while a worker is unjoined.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(defstruct Holder
  (:lifetimes r)
  (a (arena.Arena r)))

(define (rewind-cleanup [h : (Holder r)]) : unit
  (let
    [_ (with-escape h.a (string.string-length (string.append "xx" "yy")))]
    unit))

(define (main) : i64
  (let
    [owner (arena.make-atomic)]
    [text (in-arena owner (string.append "owned" "-text"))]
    (match (ti.spawn
      (lambda () : i64
        (string.string-length text)))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w)
        (with ([h (Holder owner) rewind-cleanup]) 0)
        (ti.join-value-or (ti.join w) -1)])))