;; #9262: passing a lifetime-permuting recursive enum `(Swp r1 r2)` where
;; `(Flip (Box (Swp r2 r1)))` swaps `r1`/`r2` into `Leaf (-> (in r1 ti.SpawnResult))`
;; must not short-circuit on the nominal name alone; it must visit the permuted
;; instantiation, mark `g-owner` unjoined, and reject `with-escape g-owner` with E0212.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define g-owner
  (arena.make-atomic))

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
    [dummy : i64 0]
    [f
      (lambda () : ti.SpawnResult
        (let
          [text (in-arena g-owner (string.append "owned" "-text"))]
          (ti.spawn
            (lambda () : i64
              (string-length text)))))]
    [s (Swp.Flip (box (Swp.Leaf f (& dummy))))]
    (run-swp (& s))
    (with-escape g-owner (in-arena g-owner 42))))