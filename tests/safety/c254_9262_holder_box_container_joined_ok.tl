;; #9262 joined twin: `Holder`, `Box`, and `MaybeArena` container-bound atomic
;; arenas allow `with-escape` and `destroy-safe!` after joining spawned handles.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(defstruct Holder
  (:lifetimes r)
  (a (arena.Arena r)))

(defenum MaybeArena
  (:lifetimes r)
  (Wrap (arena.Arena r))
  (None))

(define (main) : i64
  (let
    [h (Holder (arena.make-atomic))]
    [t1 (in-arena h.a (string.append "owned" "-text"))]
    [r1
      (match (ti.spawn
        (lambda () : i64
          (string-length t1)))
        [(ti.I64SpawnErr _) 0]
        [(ti.I64SpawnOk w) (ti.join-value-or (ti.join w) -1)])]
    [e1 : i64 (with-escape h.a (in-arena h.a (cast 1 : i64)))]
    [b (box (arena.make-atomic))]
    [t2 (in-arena (deref b) (string.append "owned" "-text"))]
    [r2
      (match (ti.spawn
        (lambda () : i64
          (string-length t2)))
        [(ti.I64SpawnErr _) 0]
        [(ti.I64SpawnOk w) (ti.join-value-or (ti.join w) -1)])]
    [e2 : i64 (with-escape (deref b) (in-arena (deref b) (cast 1 : i64)))]
    [m (MaybeArena.Wrap (arena.make-atomic))]
    [r3 : i64
      (match (& m)
        [(MaybeArena.Wrap owner-ref)
          (let
            [t3 (in-arena owner-ref (string.append "owned" "-text"))]
            (match (ti.spawn
              (lambda () : i64
                (string-length t3)))
              [(ti.I64SpawnErr _) 0]
              [(ti.I64SpawnOk w) (ti.join-value-or (ti.join w) -1)]))]
        [(MaybeArena.None) 0])]
    (match h
      [(Holder owner) (arena.destroy-safe! owner)])
    (let
      [b-owner (deref b)]
      (arena.destroy-safe! b-owner))
    (match m
      [(MaybeArena.Wrap owner) (arena.destroy-safe! owner)]
      [(MaybeArena.None) unit])
    (+ (+ (+ (+ (+ r1 r2) r3) e1) e2) 10)))
