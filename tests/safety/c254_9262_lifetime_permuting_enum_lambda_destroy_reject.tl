;; #9262: an arena cannot be destroyed after a lambda in a lifetime-permuting recursive enum
;; over it started a worker whose handle is dropped.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(defenum Swp
  (:lifetimes r1 r2)
  (Leaf (-> (in r1 ti.SpawnResult)) (& r2 i64))
  (Flip (Box (Swp r2 r1))))

(define (run-swp [s : (& a (Swp r1 r2))]) : unit
  (match s
    [(Swp.Leaf f _)
      (let
        [_ (f)]
        unit)]
    [(Swp.Flip inner) (run-swp (& (deref inner)))]))

(define (main) : i64
  (let
    [owner (arena.make-atomic)]
    (let
      [dummy : i64 0]
      [f
        (lambda () : ti.SpawnResult
          (let
            [text (in-arena owner (string.append "owned" "-text"))]
            (ti.spawn
              (lambda () : i64
                (string-length text)))))]
      [s (Swp.Flip (box (Swp.Leaf f (& dummy))))]
      (run-swp (& s))
      (arena.destroy-safe! owner)
      42)))