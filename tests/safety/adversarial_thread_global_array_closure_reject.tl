;; A non-Copy closure may not escape into a global array that tasks call.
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

(define gfs : (Array (-> i64) 1)
  (array
    (lambda () : i64
      1)))

(define (main) : i64
  (let
    [t : String (string.append "heap-" "text")]
    (set!
      (array-ref gfs 0)
      (lambda () : i64
        (string-length t)))
    (+
      33
      (j
        (ok
          (ti.spawn
            (lambda () : i64
              ((array-ref gfs 0)))))))))