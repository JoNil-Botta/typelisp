;; A closure capturing a scoped-arena value may not be stored in a global.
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

(define gf : (-> i64)
  (lambda () : i64
    0))

(define (main) : i64
  (with-arena
    r
    (let
      [t : String (string.append "scoped-" "text")]
      (set!
        gf
        (lambda () : i64
          (string-length t)))))
  (+
    30
    (j
      (ok
        (ti.spawn
          (lambda () : i64
            (gf)))))))