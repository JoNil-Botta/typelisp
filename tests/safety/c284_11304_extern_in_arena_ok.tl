;; #11304 accept: a safe C extern is the FFI trust boundary, so calling one inside an atomic arena while a worker is live needs no release.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(extern (getpid) : i32)

(define (main) : i64
  (let
    [owner (arena.make-atomic)]
    [text (in-arena owner (string.append "owned" "-text"))]
    (match (ti.spawn
      (lambda () : i64
        (string.string-length text)))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w)
        (let
          [n : i64
            (in-arena
              owner
              (begin
                (getpid)
                0))]
          (+ n (ti.join-value-or (ti.join w) -1)))])))