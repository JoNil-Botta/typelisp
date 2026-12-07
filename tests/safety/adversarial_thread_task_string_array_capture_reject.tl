;; A fixed array of default-arena Strings is not transferable to a task.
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

(define (main) : i64
  (let
    [t : (Array String 1) (array (string.append "a" "b"))]
    (j
      (ok
        (ti.spawn
          (lambda () : i64
            (+ 40 (string-length (array-ref t 0)))))))))