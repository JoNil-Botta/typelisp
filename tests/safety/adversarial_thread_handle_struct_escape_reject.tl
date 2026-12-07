;; A region-tagged task handle may not be hidden in an untagged struct to skip the join.
(import stdlib.thread)
(import stdlib.iterator)
(import (thread.handle i64) as ti)

(define (j [h : ti.Handle]) : i64
  (ti.join-value-or (ti.join h) -1))

(define (ok [r : ti.SpawnResult]) : ti.Handle
  (match r
    [(ti.I64SpawnOk h) h]
    [(ti.I64SpawnErr _) (ti.Handle 0 "")]))

(import stdlib.arena)
(import stdlib.string)

(defstruct Holder
  (h ti.Handle))

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [text : String (in-arena owner (string.append "owned" "-text"))]
    (match (ti.spawn
      (lambda () : i64
        (let
          [s : i64 0]
          (for [k (iterator.range 0 3000000)]
            (set! s (+ s 1)))
          (+ (string-length text) (- s s)))))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk worker)
        (let
          [hold (Holder worker)]
          (arena.destroy-safe! owner)
          (+ 37 (j hold.h)))])))