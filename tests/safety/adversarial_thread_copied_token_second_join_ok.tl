;; A copied task token joins at most once; the second join fails cleanly.
(import stdlib.thread)
(import stdlib.iterator)
(import (thread.handle i64) as ti)

(define (j [h : ti.Handle]) : i64
  (ti.join-value-or (ti.join h) -1))

(define (ok [r : ti.SpawnResult]) : ti.Handle
  (match r
    [(ti.I64SpawnOk h) h]
    [(ti.I64SpawnErr _) (ti.Handle 0 "")]))

(define (main) : i64
  (match (thread.spawn-string
    (lambda () : String
      "abc"))
    [(ThreadStringSpawnErr _) 1]
    [(ThreadStringSpawnOk w)
      (let
        [w2 (thread.ThreadString w.token "")]
        (match (thread.join-string w)
          [(ThreadStringJoinOk s) 0]
          [(ThreadStringJoinErr _) 0])
        (match (thread.join-string w2)
          [(ThreadStringJoinOk s) 1]
          [(ThreadStringJoinErr _) 42]))]))