;; #9262 joined twin: match-bound atomic arena (direct and nested) allows
;; destroy-safe! once all spawned thread handles are joined.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(defenum MaybeArena
  (:lifetimes r)
  (Wrap (arena.Arena r))
  (Empty))

(define (main) : i64
  (let
    [a : i64
      (match (arena.make-atomic)
        [owner
          (let
            [text (in-arena owner (string.append "owned" "-text"))]
            [n : i64
              (match (ti.spawn
                (lambda () : i64
                  (string-length text)))
                [(ti.I64SpawnErr _) 0]
                [(ti.I64SpawnOk w) (ti.join-value-or (ti.join w) -1)])]
            (arena.destroy-safe! owner)
            n)])]
    [b : i64
      (match (MaybeArena.Wrap (arena.make-atomic))
        [(MaybeArena.Wrap owner)
          (let
            [text (in-arena owner (string.append "owned" "-text"))]
            [n : i64
              (match (ti.spawn
                (lambda () : i64
                  (string-length text)))
                [(ti.I64SpawnErr _) 0]
                [(ti.I64SpawnOk w) (ti.join-value-or (ti.join w) -1)])]
            (arena.destroy-safe! owner)
            n)]
        [(MaybeArena.Empty) 0])]
    (+ (+ a b) 22)))