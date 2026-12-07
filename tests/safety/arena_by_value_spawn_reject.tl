;; #10616 control: a spawned task may outlive the arena, so a capturing
;; closure made inside the arena is not admitted at a spawn.
(import stdlib.thread)
(import (thread.handle i64) as thread_i64)
(import stdlib.string)

(define (main) : i64
  (with-arena
    r
    (let
      [n : i64 (string.string-length (& (string.int->string 1234567)))]
      (match (thread_i64.spawn
        (lambda () : i64
          n))
        [(thread_i64.I64SpawnErr _) 1]
        [(thread_i64.I64SpawnOk worker)
          (match (thread_i64.join worker)
            [(thread_i64.I64JoinOk value) value]
            [(thread_i64.I64JoinErr _) 2])]))))