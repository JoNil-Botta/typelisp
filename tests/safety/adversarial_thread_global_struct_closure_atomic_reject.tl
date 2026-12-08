;; A closure capturing an atomic-arena value may not be stored in a global struct.
(import stdlib.thread)
(import stdlib.io)
(import stdlib.iterator)
(import (thread.handle i64) as ti)

(define (j [h : ti.Handle]) : i64
  (ti.join-value-or (ti.join h) -1))

(define (ok [r : ti.SpawnResult]) : ti.Handle
  (match r
    [(ti.I64SpawnOk h) h]
    [(ti.I64SpawnErr _) (io.panic "spawn failed")]))

(import stdlib.string)
(import stdlib.arena)

(defstruct Cb
  (f (-> i64)))

(define gcb : Cb
  (Cb
    (lambda () : i64
      1)))

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [t : String (in-arena owner (string.append "heap-" "text"))]
    (set!
      gcb
      (Cb
        (lambda () : i64
          (string-length t))))
    (arena.destroy-safe! owner)
    (+
      33
      (j
        (ok
          (ti.spawn
            (lambda () : i64
              (gcb.f))))))))