;; Shadowed captured locals must resolve innermost-first so enum match arms
;; do not misclassify nullary variants as local bindings shadowing a global.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import thread_global_race_cross_mod as m)

(define G : i64
  0)

(define (main) : i64
  (let
    [x : i64 0]
    (let
      [x : m.Mode (m.G)]
      (match (ti.spawn
        (lambda () : i64
          (match x
            [G
              (set! G 1)
              0])))
        [(ti.I64SpawnOk h) (ti.join-value-or (ti.join h) 1)]
        [(ti.I64SpawnErr _) 2]))))