;; A capture inside a nested lambda in the task body is still checked.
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
    [t : String (string.append "a" "b")]
    (j
      (ok
        (ti.spawn
          (lambda () : i64
            (let
              [inner
                (lambda () : i64
                  (string-length t))]
              (+ 40 (inner)))))))))