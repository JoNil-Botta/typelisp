;; #9262: match pattern binding shadows global join helper in join-helper proof.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define (real-join [w : ti.Handle]) : i64
  (match (ti.join w)
    [(ti.I64JoinOk v) v]
    [(ti.I64JoinErr _) -1]))

(define (fake-join [w : ti.Handle]) : i64
  (let
    [noop
      (lambda ([x : ti.Handle]) : i64
        0)]
    (match noop
      [real-join (real-join w)])))

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [text : String (in-arena owner (string.append "owned" "-text"))]
    (match (ti.spawn
      (lambda () : i64
        (string-length text)))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w)
        (let
          [_ : i64 (fake-join w)]
          (arena.destroy-safe! owner)
          42)])))