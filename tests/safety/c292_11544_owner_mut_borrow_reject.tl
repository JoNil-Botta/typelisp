;; #11544: a callee could store another arena in a mutably borrowed owner.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define (store-current! [r : (&mut arena.Arena)]) : unit
  (set! (deref r) (arena.current)))

(define (main) : i64
  (let
    [s : arena.Arena (arena.make-atomic)]
    (begin
      (store-current! (&mut s))
      (match (ti.spawn
        (lambda () : i64
          (with-escape s (string.string-length (string.append "a" "b")))))
        [(ti.I64SpawnErr _) 1]
        [(ti.I64SpawnOk w)
          (let
            [n (string.string-length (string.append "ma" "in"))]
            (+ n (ti.join-value-or (ti.join w) -1)))]))))