;; #9262: unjoined handle created in with-escape scratch operand when `try` early-returns on Err.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(defenum I64Result
  (Ok i64)
  (Err i64))

(define (run [r : I64Result]) : I64Result
  (let
    [owner (arena.make-atomic)]
    [text (in-arena owner (string.append "owned" "-text"))]
    (I64Result.Ok
      (with-escape
        (begin
          (match (ti.spawn
            (lambda () : i64
              (string-length text)))
            [(ti.I64SpawnErr _) unit]
            [(ti.I64SpawnOk _) unit])
          owner)
        (let
          [v : i64 (try r)]
          (while true
            unit)
          v)))))

(define (main) : i64
  (match (run (I64Result.Err 1))
    [(I64Result.Ok n) n]
    [(I64Result.Err e) e]))