;; Spawned tasks may safely read immutable Sync globals (scalar, String, struct)
;; and local variables shadowing mutable globals.
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(defstruct Config
  (base i64)
  (label String))

(define readonly-base : i64
  20)
(define readonly-cfg : Config
  (Config 10 "hello"))
(define shadowed-mutable : i64
  0)

(define (worker) : i64
  (+
    readonly-base
    (+ readonly-cfg.base (string.string-length (& readonly-cfg.label)))))

(define (main) : i64
  (set! shadowed-mutable 99)
  (let
    [shadowed-mutable : i64 7]
    (match (ti.spawn
      (lambda () : i64
        (+ (worker) shadowed-mutable)))
      [(ti.I64SpawnOk h) (ti.join-value-or (ti.join h) 1)]
      [(ti.I64SpawnErr _) 2])))