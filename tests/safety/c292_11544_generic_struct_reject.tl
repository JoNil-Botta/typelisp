;; #11544: a generated struct with an arena field cannot cross to a worker.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import c292_11544_wrapper)
(import (c292_11544_wrapper.wrapper arena.Arena) as wrapped)

(define (main) : i64
  (let
    [s (wrapped.Wrap (arena.make-atomic) 1)]
    (match (ti.spawn
      (lambda () : i64
        (with-escape s.value (string.string-length (string.append "a" "b")))))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w)
        (let
          [n
            (string.string-length (in-arena s.value (string.append "ma" "in")))]
          (+ n (ti.join-value-or (ti.join w) -1)))])))